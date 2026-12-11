defmodule NervesMCP.DeviceProbe do
  @moduledoc """
  Detects what is on the other end of a device's connection and decides which
  MCP tools should be exposed. One runs per device.

  When no MCP activity has happened for `idle_threshold` ms, a small probe is
  sent to the device. A device that is already `:down` or `:unknown` is probed
  on every tick instead, so a busy client does not hold off the recovery.

  The probe turns off the console's line history, which would otherwise keep
  every probe in memory on the device (see
  `NervesMCP.Connection.EvalTemplate.probe_code/0`), then evaluates the Nerves
  firmware UUID and classifies the connection into one of:

    * `:nerves`  — Elixir evaluated and a firmware UUID came back (confirmed Nerves)
    * `:elixir`  — Elixir evaluated but no UUID (Elixir runs, not a Nerves device)
    * `:shell`   — bytes came back but no valid Elixir result (some other serial)
    * `:down`    — nothing came back at all
    * `:unknown` — not probed yet / could not determine

  The probe is resilient: a device that returns *some* output but cannot run
  Elixir degrades to `:shell` rather than reporting failure, so the server can
  still offer raw shell tools (see `NervesMCP.Tools.ShellEval`).

  `:shell` is only ever an inference: output arrived but no Elixir result did
  within the probe timeout, and the output can be nothing more than the echo of
  the probe itself. A Nerves device that is slow to answer, such as one just
  connected, looks exactly like that once. So it takes three such results in a
  row to switch to `:shell`. Until then a device that was `:down` or `:unknown`
  stays `:unknown`, which is probed on every tick, and one already in `:nerves`
  or `:elixir` keeps its mode. Any other result resets the count.

  `NervesMCP.Server.server/0` reads every device's `mode/1` on each request to
  pick the `device_eval` implementation, and `NervesMCP.Tools.Device` reads it
  to refuse calls while the device is down. On a mode change `notifications/tools/list_changed`
  is broadcast for the clients holding an open stream.
  """

  use GenServer

  alias EMCP.Transport.StreamableHTTP
  alias NervesMCP.Devices

  require Logger

  @idle_threshold 10_000
  @tick 2_000
  @probe_timeout 4_000
  @recovering_modes [:down, :unknown]
  @shell_confirmations 3

  @type mode() :: :nerves | :elixir | :shell | :down | :unknown

  @type status() :: %{
          mode: mode(),
          detail: String.t(),
          idle_ms: integer() | nil,
          last_probe_ms_ago: integer() | nil
        }

  # Public API

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    device = Keyword.fetch!(opts, :device)
    GenServer.start_link(__MODULE__, device, name: Devices.via(device, __MODULE__))
  end

  @doc "Current detected mode. Fast, non-blocking; falls back to `:unknown`."
  @spec mode(Devices.name()) :: mode()
  def mode(device) do
    GenServer.call(Devices.via(device, __MODULE__), :mode, 1_000)
  catch
    :exit, _ -> :unknown
  end

  @doc "Full status map for the device_status tool."
  @spec status(Devices.name()) :: status()
  def status(device) do
    GenServer.call(Devices.via(device, __MODULE__), :status, 1_000)
  catch
    :exit, _ ->
      %{mode: :unknown, detail: "probe not running", idle_ms: nil, last_probe_ms_ago: nil}
  end

  @doc "Record MCP activity so the idle timer does not probe during active use."
  @spec touch(Devices.name()) :: :ok
  def touch(device) do
    GenServer.cast(Devices.via(device, __MODULE__), :touch)
  end

  @doc "Run a probe synchronously in the caller and update the cached mode."
  @spec refresh(Devices.name(), non_neg_integer()) :: {mode() | :busy, String.t()}
  def refresh(device, timeout \\ @probe_timeout) do
    result = run_probe(device, timeout)
    GenServer.cast(Devices.via(device, __MODULE__), {:set_result, result})
    result
  end

  @doc """
  Apply a UUID read the caller already has, with no probe of its own.

  `is_device_up` and `is_device_updated_to` evaluate the same UUID read the
  probe does, so their answer classifies the same way. Handing it over beats
  `refresh/1`, which spends up to another #{@probe_timeout} ms past a deadline
  the tool is already near, and which can cast a `:down` over a poll that just
  succeeded. The cast lands on the same path a probe result does, so a mode
  change still logs and still broadcasts `tools/list_changed`.
  """
  @spec record_eval(Devices.name(), String.t()) :: :ok
  def record_eval(device, result) when is_binary(result) do
    GenServer.cast(Devices.via(device, __MODULE__), {:set_result, classify({:ok, result})})
  end

  # GenServer callbacks

  @impl true
  def init(device) do
    Logger.metadata(device: device)
    schedule_tick()
    # Start as if already idle so we probe shortly after boot.
    now = mono()

    {:ok,
     %{
       device: device,
       mode: :unknown,
       detail: "not yet probed",
       last_activity: now - @idle_threshold,
       last_probe: nil,
       probing?: false,
       task_ref: nil,
       shell_results: 0
     }}
  end

  @impl true
  def handle_call(:mode, _from, state), do: {:reply, state.mode, state}

  def handle_call(:status, _from, state) do
    now = mono()

    status = %{
      mode: state.mode,
      detail: state.detail,
      idle_ms: now - state.last_activity,
      last_probe_ms_ago: state.last_probe && now - state.last_probe
    }

    {:reply, status, state}
  end

  @impl true
  def handle_cast(:touch, state) do
    {:noreply, %{state | last_activity: mono()}}
  end

  def handle_cast({:set_result, result}, state) do
    {:noreply, %{apply_result(state, result) | last_probe: mono()}}
  end

  @impl true
  def handle_info(:tick, state) do
    schedule_tick()
    {:noreply, maybe_probe(state)}
  end

  def handle_info({:probe_result, result}, state) do
    state = apply_result(state, result)
    {:noreply, %{state | probing?: false, task_ref: nil, last_probe: mono()}}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{task_ref: ref} = state) do
    # Backstop: if the probe task crashed before replying, clear the flag so we
    # do not get stuck never probing again.
    if reason == :normal do
      {:noreply, state}
    else
      {:noreply, %{state | probing?: false, task_ref: nil, last_probe: mono()}}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # Probing

  defp maybe_probe(%{probing?: true} = state), do: state

  # A device that is already down probes on every tick. Waiting for the client
  # to go idle first means a busy client blocks the recovery it is waiting for.
  defp maybe_probe(%{mode: mode} = state) when mode in @recovering_modes do
    start_probe(state)
  end

  defp maybe_probe(state) do
    now = mono()
    idle = now - state.last_activity
    since_probe = if state.last_probe, do: now - state.last_probe, else: @idle_threshold

    if idle >= @idle_threshold and since_probe >= @idle_threshold do
      start_probe(state)
    else
      state
    end
  end

  defp start_probe(state) do
    parent = self()
    device = state.device

    {_pid, ref} =
      spawn_monitor(fn ->
        send(parent, {:probe_result, run_probe(device, @probe_timeout)})
      end)

    %{state | probing?: true, task_ref: ref}
  end

  @doc false
  @spec run_probe(Devices.name(), non_neg_integer()) :: {mode() | :busy, String.t()}
  def run_probe(device, timeout) do
    raw =
      try do
        case Devices.module(device) do
          {:ok, module} -> module.probe(device, timeout)
          {:error, _reason} -> :down
        end
      catch
        :exit, _ -> :down
        kind, reason -> {:error, {kind, reason}}
      end

    classify(raw)
  end

  defp classify({:ok, result}) do
    trimmed = String.trim(result)

    cond do
      trimmed == "" ->
        {:elixir, "Elixir responded with no output"}

      String.starts_with?(trimmed, "ERROR:") ->
        {:elixir, "Elixir runs; Nerves.Runtime unavailable"}

      trimmed == "nil" ->
        {:elixir, "Elixir runs; no firmware UUID (not provisioned?)"}

      Regex.match?(~r/^"[^"\s]+"$/, trimmed) ->
        {:nerves, "firmware UUID #{String.trim(trimmed, ~s|"|)}"}

      true ->
        {:elixir, "Elixir runs; unexpected UUID response"}
    end
  end

  defp classify(:noise), do: {:shell, "serial responded but did not run Elixir"}
  defp classify(:down), do: {:down, "no response from device"}
  defp classify(:busy), do: {:busy, "device busy (evaluation in flight)"}
  defp classify({:error, reason}), do: {:unknown, "probe error: #{inspect(reason)}"}

  # Don't overwrite a known mode just because the device was momentarily busy, but a busy
  # result still breaks a run of shell results.
  defp apply_result(state, {:busy, _detail}), do: %{state | shell_results: 0}

  defp apply_result(%{mode: mode} = state, {:shell, _detail}) when mode != :shell do
    case state.shell_results + 1 do
      @shell_confirmations = count ->
        set_mode(%{state | shell_results: 0}, :shell, shell_detail(count))

      count when mode in @recovering_modes ->
        set_mode(%{state | shell_results: count}, :unknown, shell_detail(count))

      count ->
        %{state | shell_results: count}
    end
  end

  defp apply_result(state, {mode, detail}),
    do: set_mode(%{state | shell_results: 0}, mode, detail)

  defp set_mode(state, mode, detail) do
    if mode != state.mode do
      Logger.info("DeviceProbe: #{state.mode} -> #{mode} (#{detail})")
      broadcast_tools_changed()
    end

    %{state | mode: mode, detail: detail}
  end

  defp shell_detail(count),
    do: "output but no Elixir result, #{count} of #{@shell_confirmations} probes in a row"

  defp broadcast_tools_changed() do
    StreamableHTTP.broadcast(EMCP.SessionStore.ETS, %{
      "jsonrpc" => "2.0",
      "method" => "notifications/tools/list_changed"
    })
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp schedule_tick(), do: Process.send_after(self(), :tick, @tick)

  defp mono(), do: System.monotonic_time(:millisecond)
end
