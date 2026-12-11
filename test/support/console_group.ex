defmodule NervesMCP.Test.ConsoleGroup do
  @moduledoc """
  OTP's own `group`, the io server a device's IEx reads its lines from, behind a
  stand-in for `user_drv`.

  The driver answers what `group` asks of it for output and for `:io.getopts/1`,
  and nothing more, so no input ever arrives. Code given to `eval/2` runs in the
  shell process, the way an IEx evaluator does on the device, so the group is
  its group leader.

  ### API

    * `start/1` — start a group with a shell, as on a device console, or
      `:noshell` for one without
    * `eval/2` — evaluate a string in the shell and return what it printed
    * `line_history?/1` — whether the group keeps the lines typed at it
    * `stop/1` — stop the group, its driver and its shell
  """

  @type t() :: %{group: pid(), driver: pid(), shell: pid()}

  @spec start(:shell | :noshell) :: t()
  def start(kind) do
    driver = spawn(fn -> drive("") end)
    shell = spawn(&shell/0)

    group =
      case kind do
        :shell ->
          :group.start(driver, shell, dumb: false)

        :noshell ->
          group = :group.start(driver, :noshell)
          Process.group_leader(shell, group)
          group
      end

    %{group: group, driver: driver, shell: shell}
  end

  @spec eval(t(), String.t()) :: String.t()
  def eval(console, code) do
    send(console.shell, {:eval, code, self()})

    receive do
      {:evaluated, ^code} -> :ok
    after
      5_000 -> raise "the shell never finished evaluating"
    end

    send(console.driver, {:take_output, self()})

    receive do
      {:output, output} -> output
    end
  end

  @spec line_history?(t()) :: boolean()
  def line_history?(console) do
    console.group |> :io.getopts() |> Keyword.fetch!(:line_history)
  end

  @spec stop(t()) :: :ok
  def stop(console) do
    Enum.each([console.group, console.driver, console.shell], &Process.exit(&1, :kill))
  end

  # A shell that returns would take the group down with it.
  defp shell() do
    receive do
      {:eval, code, from} ->
        Code.eval_string(code)
        send(from, {:evaluated, code})
        shell()
    end
  end

  defp drive(output) do
    receive do
      {group, {:put_chars_sync, _encoding, chars, from}} ->
        send(group, {:reply, from, :ok})
        drive(output <> IO.chardata_to_string(chars))

      {group, :get_unicode_state} ->
        send(group, {self(), :get_unicode_state, true})
        drive(output)

      {group, :get_terminal_state} ->
        send(group, {self(), :get_terminal_state, %{stdin: true, stdout: true, stderr: true}})
        drive(output)

      {:take_output, from} ->
        send(from, {:output, output})
        drive("")

      _other ->
        drive(output)
    end
  end
end
