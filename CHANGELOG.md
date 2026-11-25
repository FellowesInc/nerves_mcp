# Changelog

All notable changes to this fork are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Added

- Several devices on one server. Each `--device NAME=TARGET` names a device,
  once per device, and `config :nerves_mcp, :devices` takes a list of
  `{name, connection}`. Every device tool takes a `device` argument, which can
  be left out when only one device is configured, and `list_devices` lists the
  names with each device's connection and mode. Each device runs its own
  connection, probe and output history under a supervisor of its own,
  registered by name in a `Registry`, so one device dropping off leaves the
  others alone. A single device given the old way runs as the device `default`
  and needs no `device` argument. Devices are checked before anything starts, so
  a duplicate name or a missing `:type`, `:host` or `:port` fails with a message
  that names the device. Every log line from a device's processes carries
  `device=<name>`.
- A learned device address for SSH. While the device's name answers, the
  address it resolves to is cached per developer under the user cache
  directory. When the name stops resolving after a reboot, the connection
  alternates between the name and the cached address, and runs nothing on the
  address until the device there reports the expected hostname. An address that
  answers as another device is dropped. With no usable address, the down error,
  `is_device_up` and `device_status` tell the agent to ask the user for the IP.
- `set_device_address` gives the connection an address for a name that won't
  resolve. It goes through the same hostname check and is cached on a match.
- `--no-repl` starts the server without the stdin console and blocks instead, so
  it survives stdin EOF and can run from a background shell or under a process
  supervisor.
- `device_output` returns session output buffered since a cursor, for reading
  from a process spawned on the device that keeps printing after `device_eval`
  returned.
- A `mix check` alias that runs `hex.audit`, `compile --warnings-as-errors`,
  `format --check-formatted`, `credo`, `deps.unlock --check-unused`, `dialyzer`
  and `spellweaver.check`, plus a `.cspell.json` that keeps cspell out of
  `_build` and `deps`.
- A test harness. `test/support/ssh_daemon.ex` runs an Erlang `:ssh` daemon with
  an IEx shell on loopback, the same stack `nerves_ssh` runs on a device, so the
  eval protocol is tested against real echo and line editing.
- Tests for CLI option parsing into the application env.
- A README section for every tool the server exposes, the `--pass` and
  `--no-repl` flags, and the loopback bind.

### Changed

- The MCP HTTP server binds to `ip: :loopback`. Bandit listened on every
  interface and `/mcp` has no authentication, so anyone on the same network
  could run code on the connected device through `device_eval`.
- Tools that need a live device stay listed when the device is down and return
  an error pointing at `is_device_up`, instead of disappearing from the tool
  list.
- Dependencies with advisories are bumped: bandit 1.12.5, mint 1.10.0, req
  0.7.4, hpax 1.0.4, plug 1.20.3, thousand_island 1.5.0. `mix hex.audit` is
  clean.
- credo 1.7.19, which runs on Elixir 1.20 where 1.7.16 crashed. The 108 strict
  findings are fixed in the code, not in `.credo.exs`.
- `spellweaver.check` runs last in the check alias. It ends in `System.halt`, so
  anything after it never ran.
- Any target under `/dev/` is a serial device, not only `/dev/tty*`, `/dev/cu.*`
  and `/dev/serial*`. A udev symlink such as `/dev/board1-console` used to be
  taken for an SSH host, and `--device` has no per-device `--serial` to force
  it. An SSH host never starts with `/`, so no working target changes meaning.
- A stop waits at most 1 s for open HTTP connections, down from
  ThousandIsland's 15 s default. A client's `GET /mcp` event stream never ends
  on its own, so stopping the server while one was open always took the full
  15 s. A request still running at the stop gets the 1 s to finish.

### Fixed

- The probe no longer grows the device's memory until the OOM killer reboots
  it. The shell's `group` keeps every line typed at it with no cap, and the
  marker makes every probe a new line, so a serial console grew about 40 MB a
  day on a 32-bit board. The probe now turns that history off with
  `:io.setopts(line_history: false)` before it reads the UUID. A reboot turns
  it back on, and the first probe after one turns it off again. An OTP without
  the option answers `{:error, :enotsup}`, and the probe goes ahead.
- A serial console run by `nbtty --wait-input` is no longer reported `down`
  after every boot. nbtty drops all input and output
  until a read carries a carriage return, and the probe only ever sent `\n`.
  The probe now ends in `\r`. The one that wakes the console is dropped whole,
  and the next one, a tick later, gets its answer.
- Device output that isn't valid UTF-8 no longer fails the call. A stray byte
  on a serial console, which a reset or the wrong baud rate leaves behind, made
  `JSON.encode!/1` raise `{:invalid_byte, 207}` on the response, and the client
  saw only a failed POST. `device_output` kept failing until the byte rolled out
  of the history. Invalid sequences now come back as U+FFFD, from
  `device_output` and from everything that reads an eval's result:
  `device_eval`, `device_eval_output`, both shell variants, `grep_dmesg`,
  `grep_ring_logger` and the probe.
- `--user`, `--ssh-port` and `--pass` only apply to SSH connections, and
  `--speed` only to serial. `--ssh-port` used to overwrite a serial
  connection's `:port`, which is its device path.
- `mix nerves_mcp` no longer ignores its own arguments when
  `config/config.exs` names a `:connection`. `app.start` ran first and brought
  up Bandit and the connection on the config port and host, then the CLI started
  a second set. Bandit's child id is a fresh reference every time, so both
  listeners survived. The task now runs `app.config`, parses the args into the
  application env, and starts after that. The escript, whose wrapper starts the
  application before `main/1` can parse anything, stops the config-started
  children before starting its own.
- The MCP port is checked against 1..65535 and raises an `ArgumentError` naming
  the bad value, instead of reaching Bandit as `0`, a negative number or `nil`.
  `0` means "any free port" to the OS, but the startup banner and the
  `claude mcp add` hint would both print `0`, so it is rejected with the rest.
- Eval payload handling in the SSH connection.
- `grep_ring_logger` handles the map entries `RingLogger.get/1` returns.
- Elixir 1.20 warnings that failed `compile --warnings-as-errors`: `split_utf8/1`
  and `trailing_incomplete_bytes/2` pin the size variables in their binary
  matches.
- The unreachable catch-all in `DeviceProbe.classify/1`, which dialyzer reported
  as `pattern_match_cov` once `probe/1` had a spec in both connection modules.

## v0.1.0

Forked from [lawik/nerves_mcp](https://github.com/lawik/nerves_mcp).
