defmodule Arkab.Transport.UartTest do
  use ExUnit.Case, async: true

  alias Arkab.Transport.Uart

  # A Mac ran out of processes after a day of retrying an unplugged adapter:
  # every failed open left its UART, and the UART's helper program, behind.
  test "a port that does not open leaves no UART behind" do
    if Uart.available?() do
      links = fn -> self() |> Process.info(:links) |> elem(1) |> MapSet.new() end
      before = links.()

      for _ <- 1..3,
          do: assert({:error, _} = Uart.open("/dev/arkab-no-such-port", baud: 9600))

      assert links.() == before
    end
  end

  defmodule Recorder do
    @moduledoc "Stands in for Circuits.UART: remembers which lines were asked for."
    def set_dtr(pid, on) do
      send(pid, {:line, :dtr, on})
      :ok
    end

    def set_rts(pid, on) do
      send(pid, {:line, :rts, on})
      {:error, :enotty}
    end
  end

  # RTS on and DTR off, as LiveChess ends up: neither leaves long answers cut
  # short on a Mac, and DTR on cuts an old wooden board short on a loop.
  test "an opened port gets RTS on and DTR off, and a refusal does not matter" do
    assert :ok = Uart.power_line(Recorder, self(), "/dev/cu.usbserial-test")
    assert_received {:line, :dtr, false}
    assert_received {:line, :rts, true}
  end

  test "toggle_lines drops RTS before reasserting RTS on and DTR off" do
    assert :ok = Uart.toggle_lines(Recorder, self(), "/dev/ttyUSB0")
    assert_received {:line, :dtr, false}
    assert_received {:line, :rts, false}
    assert_received {:line, :dtr, false}
    assert_received {:line, :rts, true}
  end

  test "attach_stable_links prefers by-path, then by-id, keeping raw fallback" do
    raw = [
      %{port: "/dev/ttyUSB0", device: "/dev/ttyUSB0", description: "FTDI"},
      %{port: "/dev/ttyUSB1", device: "/dev/ttyUSB1", description: "CP2102"},
      %{port: "/dev/ttyACM0", device: "/dev/ttyACM0", description: "DGT"}
    ]

    links = %{
      "/dev/ttyUSB0" => %{
        by_path: "/dev/serial/by-path/pci-0000:01:00.0-usb-0:1.1:1.0-port0",
        by_id: "/dev/serial/by-id/usb-FTDI_FT232R_A1-if00-port0"
      },
      "/dev/ttyUSB1" => %{
        by_path: nil,
        by_id: "/dev/serial/by-id/usb-Silicon_Labs_CP2102-if00-port0"
      }
    }

    enriched = Uart.attach_stable_links(raw, links)

    assert Enum.map(enriched, & &1.port) == [
             "/dev/serial/by-path/pci-0000:01:00.0-usb-0:1.1:1.0-port0",
             "/dev/serial/by-id/usb-Silicon_Labs_CP2102-if00-port0",
             "/dev/ttyACM0"
           ]

    assert Uart.same_port?("/dev/ttyUSB0", Enum.at(enriched, 0))

    assert Uart.same_port?(
             "/dev/serial/by-id/usb-FTDI_FT232R_A1-if00-port0",
             Enum.at(enriched, 0)
           )

    refute Uart.same_port?("/dev/ttyUSB1", Enum.at(enriched, 0))
  end

  test "match_replacement recovers re-enumerated USB serial ports by identity or single adapter" do
    candidates = [
      %{
        port: "/dev/serial/by-path/usb-1.2",
        device: "/dev/ttyUSB1",
        by_path: "/dev/serial/by-path/usb-1.2",
        by_id: "/dev/serial/by-id/ftdi-A",
        vendor_id: 0x0403,
        product_id: 0x6001,
        serial_number: "FT001"
      },
      %{
        port: "/dev/serial/by-path/usb-1.3",
        device: "/dev/ttyUSB2",
        by_path: "/dev/serial/by-path/usb-1.3",
        by_id: "/dev/serial/by-id/cp-B",
        vendor_id: 0x10C4,
        product_id: 0xEA60,
        serial_number: "CP002"
      }
    ]

    # Matches by by_path first.
    assert Uart.match_replacement(
             "/dev/ttyUSB0",
             %{by_path: "/dev/serial/by-path/usb-1.2"},
             candidates
           ) == "/dev/ttyUSB1"

    # Matches by serial_number when moved to another USB socket.
    assert Uart.match_replacement(
             "/dev/ttyUSB0",
             %{by_path: "/dev/serial/by-path/usb-1.1", serial_number: "CP002"},
             candidates
           ) == "/dev/ttyUSB2"

    # Matches by unique vendor_id + product_id.
    assert Uart.match_replacement(
             "/dev/ttyUSB0",
             %{vendor_id: 0x0403, product_id: 0x6001},
             candidates
           ) == "/dev/ttyUSB1"

    # Single unused adapter replacement when another port is already active.
    assert Uart.match_replacement(
             "/dev/ttyUSB0",
             %{},
             candidates,
             MapSet.new(["/dev/ttyUSB2"])
           ) == "/dev/ttyUSB1"

    # Ambiguous when two unused adapters exist and no fingerprint matches.
    assert Uart.match_replacement("/dev/ttyUSB0", %{}, candidates) == nil
  end
end
