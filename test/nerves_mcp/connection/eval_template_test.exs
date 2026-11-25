defmodule NervesMCP.Connection.EvalTemplateTest do
  use ExUnit.Case, async: true

  alias NervesMCP.Connection.EvalTemplate
  alias NervesMCP.Connection.EvalTemplate.Matcher
  alias NervesMCP.Test.ConsoleGroup

  describe "wrapping" do
    test "the wrapped code is a single expression that carries the code as base64" do
      code = ~s|IO.puts("hi")|
      wrapped = EvalTemplate.eval(code, "ABCD")

      assert wrapped =~ ~s|IO.puts("ABCD_START")|
      assert wrapped =~ ~s|IO.puts("ABCD_END")|
      assert decoded_payload(wrapped) == code
    end

    test "eval_output carries the same payload" do
      code = ~s|IO.puts("hi")|

      assert decoded_payload(EvalTemplate.eval_output(code, "ABCD")) == code
    end

    # A 5 KB module used to arrive truncated, because the remote line editor cuts a
    # single long line short.
    test "a large payload is broken into lines no wider than 76 bytes" do
      code = String.duplicate("x = 1\n", 4_000)
      wrapped = EvalTemplate.eval(code, "ABCD")

      assert decoded_payload(wrapped) == code

      assert wrapped
             |> String.split("\n")
             |> Enum.all?(&(byte_size(&1) <= 76))
    end

    test "quotes, backslashes and non-UTF8 bytes survive the round trip" do
      code = ~S|x = "a\"b\\c" <> <<0xFF, 0x00>>|

      assert decoded_payload(EvalTemplate.eval(code, "ABCD")) == code
    end

    test "markers are 16 hex characters and do not repeat" do
      marker = EvalTemplate.marker()

      assert marker =~ ~r/^[0-9A-F]{16}$/
      refute marker == EvalTemplate.marker()
    end

    test "shell wrapping stays plain shell" do
      assert EvalTemplate.shell_eval("uname -a", "ABCD") ==
               "echo 'ABCD_START'\nuname -a\necho 'ABCD_END'\n"

      assert EvalTemplate.shell_eval_output("uname -a", "ABCD") =~ "uname -a 2>&1"
    end
  end

  describe "the probe" do
    # The shell's group keeps every line typed at it, and the marker makes each
    # probe a new line. On a serial console that was about 40 MB a day.
    test "turns off the console's line history" do
      console = start_console(:shell)
      assert ConsoleGroup.line_history?(console)

      output = ConsoleGroup.eval(console, EvalTemplate.eval(EvalTemplate.probe_code(), "ABCD"))

      assert output =~ "ABCD_END"
      refute ConsoleGroup.line_history?(console)
    end

    # A group with no shell refuses the option, the same way any group on OTP 25
    # does. The host has no Nerves.Runtime, so reaching the UUID read is as far
    # as the probe gets here.
    test "still reads the UUID when the console can't turn history off" do
      console = start_console(:noshell)
      assert :io.setopts(console.group, line_history: false) == {:error, :enotsup}

      output = ConsoleGroup.eval(console, EvalTemplate.eval(EvalTemplate.probe_code(), "ABCD"))

      assert output =~ "Nerves.Runtime.KV.get_active/1 is undefined"
    end
  end

  describe "matching elixir output" do
    test "picks the result out from between the markers" do
      assert {:done, "6\r\n"} = feed(matcher(), ["ABCD_START\r\n6\r\nABCD_END\r\n"])
    end

    test "a marker split across two chunks still matches" do
      assert {:done, "6\r\n"} = feed(matcher(), ["ABCD_ST", "ART\r\n6\r\nABCD_", "END\r\n"])
    end

    test "matches byte by byte" do
      chunks = for <<byte <- "ABCD_START\r\n6\r\nABCD_END\r\n">>, do: <<byte>>

      assert {:done, "6\r\n"} = feed(matcher(), chunks)
    end

    # The pty echoes everything that was typed, so the source line holding the
    # marker comes back before the device prints it.
    test "the echo of the sent code is skipped" do
      echo = ~s|  IO.puts("ABCD_START")\r\n  IO.puts("ABCD_END")\r\n|

      assert {:done, "42\r\n"} =
               feed(matcher(), [echo, "ABCD_START\r\n42\r\nABCD_END\r\n"])
    end

    test "output spanning many chunks is collected whole" do
      chunks = ["ABCD_START\r\n"] ++ List.duplicate("noise\r\n", 100) ++ ["ABCD_END\r\n"]

      assert {:done, result} = feed(matcher(), chunks)
      assert result == String.duplicate("noise\r\n", 100)
    end

    # The port hands over whatever bytes have arrived, so a two-byte character
    # can land half in one chunk and half in the next. Neither half on its own is
    # valid UTF-8.
    test "a character split across two chunks is tolerated" do
      <<first::binary-size(1), second::binary-size(1)>> = "é"

      assert {:done, "é\r\n"} =
               feed(matcher(), ["ABCD_START\r\n", first, second, "\r\nABCD_END\r\n"])
    end

    # Line noise inside the fence, at a reset or the wrong baud rate.
    test "a byte that isn't UTF-8 becomes a replacement character" do
      assert {:done, "\uFFFDok\r\n"} =
               feed(matcher(), ["ABCD_START\r\n", <<0xCF>>, "ok\r\nABCD_END\r\n"])
    end

    test "the UART anchor matches the newline before the marker" do
      uart = Matcher.new("ABCD", :elixir, anchor: :leading)

      assert {:done, "6\r"} = feed(uart, ["junk\nABCD_START\r6\r\nABCD_END\r\n"])
    end
  end

  describe "matching shell output" do
    test "strips the newlines the echo leaves behind" do
      shell = Matcher.new("ABCD", :shell)

      assert {:done, "Linux"} = feed(shell, ["ABCD_START\r\nLinux\r\nABCD_END"])
    end

    test "a byte that isn't UTF-8 becomes a replacement character" do
      shell = Matcher.new("ABCD", :shell)

      assert {:done, "\uFFFDok"} = feed(shell, ["ABCD_START\r\n", <<0xCF, "ok\r\nABCD_END">>])
    end
  end

  describe "output?/1" do
    test "is false until something other than whitespace arrives" do
      {:cont, matcher} = Matcher.feed(matcher(), "\r\n \r\n")
      refute Matcher.output?(matcher)

      {:cont, matcher} = Matcher.feed(matcher, "some noise")
      assert Matcher.output?(matcher)
    end
  end

  defp start_console(kind) do
    console = ConsoleGroup.start(kind)
    on_exit(fn -> ConsoleGroup.stop(console) end)
    console
  end

  defp matcher(), do: Matcher.new("ABCD", :elixir)

  defp feed(matcher, chunks) do
    Enum.reduce_while(chunks, {:cont, matcher}, fn chunk, {:cont, matcher} ->
      case Matcher.feed(matcher, chunk) do
        {:done, result} -> {:halt, {:done, result}}
        {:cont, matcher} -> {:cont, {:cont, matcher}}
      end
    end)
  end

  # What the device would decode back out of the wrapped expression.
  defp decoded_payload(wrapped) do
    [_, rest] = String.split(wrapped, ~s|~S"""\n|, parts: 2)
    [base64, _] = String.split(rest, ~s|\n"""|, parts: 2)

    Base.decode64!(base64, ignore: :whitespace)
  end
end
