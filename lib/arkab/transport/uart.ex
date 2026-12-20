defmodule Arkab.Transport.Uart do
  @moduledoc """
  A real serial port, through `circuits_uart`.

  The library is C code and is not always there: it is left out of the build
  on Windows unless asked for (see `mix.exs` and the README). So it is never
  named at compile time - the module is looked up when a port is opened, and
  `available?/0` says whether there is anything to open one with.

  Port names: `COM3` on Windows, `/dev/ttyUSB0` or `/dev/ttyACM0` on Linux,
  `/dev/cu.usbserial-...` or `/dev/cu.usbmodem...` on a Mac (a DGT USB
  board is a serial port to the system; the RS232 models hang on a USB
  adapter).

  A Mac lists every serial device twice, as `/dev/tty.X` and `/dev/cu.X`.
  The `tty.` one is for dial-in: opening it waits for a modem's carrier
  signal, which a chess board never sends. Only the `cu.` one is offered
  (`one_per_device/1`), so nobody has to know that.

  After every open RTS is switched on and DTR off, which is what DGT's own
  LiveChess ends up with (a USB capture of it, 2026-11-21: it opens with
  both on and drops DTR a second later). A DGT RS-232 board borrows the
  voltage for its transmitter from the host's lines, so with neither
  asserted - a Unix asks for neither, a Mac leaves whatever its adapter's
  driver likes - long answers fade out after a few bytes with a zero last.
  With DTR on as well, an old wooden board (firmware 1.9) on a loop does
  exactly the same: 0 of 15 whole boards complete with DTR on, 15 of 15 with
  it off, and the five 4.2 boards on that loop answered in full either way.
  So: RTS on, DTR off, on every system and for both drivers (`power_line/3`).

  ## When the library gives up

  A `Circuits.UART` is a process that talks to a helper program, and it
  has two ways of dying that have nothing to do with whoever calls it
  (both seen on a hall's Pi, 2026-11-29):

  - the helper does not answer a call within the call's time plus 400 ms -
    a USB adapter stuck in the kernel will do that - and the process exits
    with `:port_timed_out`;
  - the helper's port sends the process a message it has no clause for,
    and it dies of a `FunctionClauseError` in `handle_info/2`. The port is
    opened with `:exit_status` and nothing handles `{port, {:exit_status,
    n}}`, which is what a helper that exits sends; that it was that
    message is a reading of the library, not an observation.

  Neither is fixed in 1.7.0, the newest there is. So, here:

  - the UART is not linked to whoever opened the port. Its death is a line
    that went away (`Arkab.Transport.watch/1` tells a driver), never the
    death of the driver, the probe or the page that opened it. A keeper
    process links them the other way only: the opener gone, the UART goes
    too, helper and all (the four hundred and sixty-two helpers below are
    not coming back);
  - `write/2` and `close/1` on a UART that is dead or stuck return instead
    of taking the caller with them, and a write is given two seconds: a
    DGT command is a handful of bytes, and an adapter that has not taken
    five of them in two seconds is not going to;
  - the library's report of those two deaths is a warning, not a crash
    (`Arkab.Transport.UartReports`): an unplugged or wedged adapter is a
    fact of hall life, not a bug. Any other death of it is reported as the
    crash it is.
  """

  @behaviour Arkab.Transport

  require Logger

  # The longest a write is given before the line counts as stuck. The
  # library's own process gives up 400 ms after this, its caller 500.
  @write_ms 2_000

  # How long a UART is given to stop before it is killed.
  @stop_ms 1_000

  # Pause between deasserting and reasserting RTS when toggling lines on reopen.
  @toggle_ms 20

  # ETS table remembering USB fingerprints and currently open raw devices for
  # hotplug re-enumeration recovery (created on first use; no supervision needed).
  @state_table :arkab_uart_state

  @doc """
  The serial library: `Circuits.UART`, unless `config :arkab, :uart_library`
  names a stand-in with the same functions (the tests do).
  """
  def library,
    do: Application.get_env(:arkab, :uart_library) || Module.concat(["Circuits", "UART"])

  @impl true
  def available?, do: Code.ensure_loaded?(library())

  @impl true
  def enumerate do
    if available?() do
      enumerate_raw()
      |> attach_stable_links(stable_links())
      |> one_per_device()
      |> Enum.sort_by(& &1.port)
    else
      []
    end
  rescue
    # Still an empty list - a port list that crashes the page helps nobody -
    # but a logged one: "no boards" with the reason swallowed cost a hall on
    # an old Mac an evening of reinstalling drivers that were fine.
    error ->
      Logger.warning(
        "serial ports could not be listed: " <> Exception.format(:error, error, __STACKTRACE__)
      )

      []
  catch
    kind, reason ->
      Logger.warning(
        "serial ports could not be listed: " <> Exception.format(kind, reason, __STACKTRACE__)
      )

      []
  end

  @doc """
  Raw serial port entries from `Circuits.UART.enumerate/0`, including USB
  metadata (`vendor_id`, `product_id`, `serial_number`) when reported.
  """
  def enumerate_raw do
    if available?() do
      library()
      |> apply(:enumerate, [])
      |> Enum.map(fn {port, info} ->
        %{
          port: port,
          device: port,
          description: info[:description] || info[:manufacturer] || "",
          vendor_id: info[:vendor_id],
          product_id: info[:product_id],
          serial_number: info[:serial_number]
        }
      end)
    else
      []
    end
  end

  @doc """
  On Linux, reads `/dev/serial/by-path` and `/dev/serial/by-id` symlinks and
  returns `%{resolved_device => %{by_path: path | nil, by_id: path | nil}}`.
  Returns `%{}` where those directories do not exist.
  """
  def stable_links(serial_root \\ "/dev/serial") do
    by_path = read_link_dir(Path.join(serial_root, "by-path"))
    by_id = read_link_dir(Path.join(serial_root, "by-id"))

    devices = MapSet.union(MapSet.new(Map.keys(by_path)), MapSet.new(Map.keys(by_id)))

    Map.new(devices, fn device ->
      {device, %{by_path: Map.get(by_path, device), by_id: Map.get(by_id, device)}}
    end)
  end

  defp read_link_dir(dir) do
    case File.ls(dir) do
      {:ok, names} ->
        names
        |> Enum.sort()
        |> Enum.reduce(%{}, fn name, acc ->
          link = Path.join(dir, name)

          case File.read_link(link) do
            {:ok, target} ->
              resolved = Path.expand(target, dir)
              Map.put_new(acc, resolved, link)

            {:error, _} ->
              acc
          end
        end)

      {:error, _} ->
        %{}
    end
  end

  @doc """
  Enriches raw enumerated ports with Linux `/dev/serial/by-path` and
  `/dev/serial/by-id` links. Prefers `by-path` (then `by-id`) as `:port` when
  present, keeping the raw device path as fallback and in `:device`.
  """
  def attach_stable_links(ports, links) when is_map(links) do
    Enum.map(ports, fn entry ->
      device = Map.get(entry, :device, entry.port)
      link = Map.get(links, device, %{})
      by_path = Map.get(link, :by_path)
      by_id = Map.get(link, :by_id)
      preferred = by_path || by_id || device

      entry
      |> Map.put(:port, preferred)
      |> Map.put(:device, device)
      |> Map.put(:by_path, by_path)
      |> Map.put(:by_id, by_id)
    end)
  end

  @doc """
  Resolves a `/dev/serial/by-path/...` or `/dev/serial/by-id/...` symlink to its
  real `/dev/tty*` device path, returning `port` unchanged when it is not a
  symlink or cannot be resolved.
  """
  def resolve_device(port) when is_binary(port) do
    case File.read_link(port) do
      {:ok, target} -> Path.expand(target, Path.dirname(port))
      {:error, _} -> port
    end
  end

  @doc """
  Returns true when `port_a` and `port_b` refer to the same serial device
  (directly, via symlink resolution, or via enumerated `device`/`by_path`/`by_id`).
  """
  def same_port?(port_a, port_b) when is_binary(port_a) and is_binary(port_b) do
    port_a == port_b or resolve_device(port_a) == resolve_device(port_b)
  end

  def same_port?(port, %{port: ep} = entry) when is_binary(port) do
    resolved = resolve_device(port)

    port in [ep, Map.get(entry, :device), Map.get(entry, :by_path), Map.get(entry, :by_id)] or
      resolved == Map.get(entry, :device, ep)
  end

  def same_port?(_a, _b), do: false

  @doc "True for Linux USB serial device paths (`/dev/ttyUSB*`, `/dev/ttyACM*`, `/dev/serial/by-*`)."
  def usb_serial_port?(port) when is_binary(port) do
    String.starts_with?(port, "/dev/ttyUSB") or
      String.starts_with?(port, "/dev/ttyACM") or
      String.starts_with?(port, "/dev/serial/by-")
  end

  def usb_serial_port?(_), do: false

  @doc """
  Finds a replacement raw device for a missing `port` (e.g. after a USB hub
  brownout re-enumerated `/dev/ttyUSB0` as `/dev/ttyUSB1`).

  Matching priority among unused candidate USB serial ports:
  1. Same `/dev/serial/by-path`
  2. Same `/dev/serial/by-id` or non-empty USB `serial_number`
  3. Unique `{vendor_id, product_id}` match
  4. Single unused `/dev/ttyUSB*` or `/dev/ttyACM*` replacement
  """
  def match_replacement(port, fingerprint, candidates, active_devices \\ MapSet.new()) do
    unused =
      Enum.filter(candidates, fn c ->
        dev = Map.get(c, :device, c.port)
        usb_serial_port?(dev) and dev != port and not MapSet.member?(active_devices, dev)
      end)

    fp = fingerprint || %{}

    with nil <- match_by_key(unused, :by_path, fp[:by_path]),
         nil <- match_by_key(unused, :by_id, fp[:by_id]),
         nil <- match_by_key(unused, :serial_number, fp[:serial_number]),
         nil <- match_by_usb_ids(unused, fp[:vendor_id], fp[:product_id]) do
      case unused do
        [single] -> Map.get(single, :device, single.port)
        _other -> nil
      end
    end
  end

  defp match_by_key(_unused, _key, value) when value in [nil, ""], do: nil

  defp match_by_key(unused, key, value) do
    case Enum.find(unused, &(Map.get(&1, key) == value)) do
      nil -> nil
      found -> Map.get(found, :device, found.port)
    end
  end

  defp match_by_usb_ids(_unused, vid, pid) when is_nil(vid) or is_nil(pid), do: nil

  defp match_by_usb_ids(unused, vid, pid) do
    case Enum.filter(unused, &(&1[:vendor_id] == vid and &1[:product_id] == pid)) do
      [single] -> Map.get(single, :device, single.port)
      _none_or_ambiguous -> nil
    end
  end

  @doc "Records the last known USB fingerprint for a configured port."
  def remember_fingerprint(port, entry) when is_binary(port) and is_map(entry) do
    table = state_table()

    fp = %{
      device: Map.get(entry, :device, port),
      by_path: Map.get(entry, :by_path),
      by_id: Map.get(entry, :by_id),
      vendor_id: Map.get(entry, :vendor_id),
      product_id: Map.get(entry, :product_id),
      serial_number: Map.get(entry, :serial_number)
    }

    :ets.insert(table, {{:fp, port}, fp})
    :ok
  end

  @doc "Returns the remembered USB fingerprint for `port`, or `nil`."
  def fingerprint(port) when is_binary(port) do
    case :ets.lookup(state_table(), {:fp, port}) do
      [{_, fp}] -> fp
      [] -> nil
    end
  end

  defp state_table do
    case :ets.whereis(@state_table) do
      :undefined ->
        try do
          :ets.new(@state_table, [:named_table, :public, :set])
        rescue
          ArgumentError -> @state_table
        end

      tid ->
        tid
    end
  end

  defp track_open(pid, device) do
    :ets.insert(state_table(), {{:open, pid}, device})
    :ok
  end

  defp untrack_open(pid) do
    :ets.delete(state_table(), {:open, pid})
    :ok
  end

  defp active_devices do
    :ets.match(state_table(), {{:open, :"$1"}, :"$2"})
    |> Enum.reduce(MapSet.new(), fn [pid, dev], acc ->
      if Process.alive?(pid), do: MapSet.put(acc, dev), else: acc
    end)
  end

  @doc """
  Drops a Mac's `/dev/tty.X` when `/dev/cu.X` is in the list too (see the
  moduledoc). Every other name passes untouched, so this is a no-op off a
  Mac.
  """
  def one_per_device(ports) do
    names = MapSet.new(ports, & &1.port)

    Enum.reject(ports, fn %{port: port} ->
      case port do
        "/dev/tty." <> device -> MapSet.member?(names, "/dev/cu." <> device)
        _other -> false
      end
    end)
  end

  @impl true
  def open(port, opts) do
    if available?() do
      settings = [
        speed: Keyword.get(opts, :baud, 9600),
        data_bits: 8,
        parity: :none,
        stop_bits: 1,
        flow_control: :none,
        active: true
      ]

      Arkab.Transport.UartReports.install()

      resolved = resolve_device(port)
      reset_lines? = Keyword.get(opts, :reset_lines, false)

      case open_device(port, resolved, settings, reset_lines?) do
        {:ok, pid, opened_device} ->
          track_open(pid, opened_device)
          record_fingerprint_for(port, opened_device)
          {:ok, pid}

        {:error, :enoent} = missing ->
          maybe_recover_enoent(port, settings, reset_lines?, missing)

        other ->
          other
      end
    else
      {:error, :no_serial_library}
    end
  end

  defp open_device(logical_port, device, settings, reset_lines?) do
    # Every UART process runs a helper program of its own, and a driver
    # retries a port that will not open from the same process, over and
    # over. A failed open used to keep its UART: one stray helper per try,
    # four hundred and sixty-two of them by the next afternoon, and then a
    # Mac with no processes left for anybody. A port that does not open
    # takes its UART down with it - also when the open itself is what
    # hung.
    with {:ok, pid} <- start() do
      case call(fn -> apply(library(), :open, [pid, device, settings]) end) do
        :ok ->
          if reset_lines?,
            do: toggle_lines(library(), pid, logical_port),
            else: power_line(library(), pid, logical_port)

          # Its helper may have gone while its lines were set: that is a
          # port that did not open.
          if Process.alive?(pid), do: {:ok, pid, device}, else: {:error, :closed}

        failed ->
          close(pid)
          {:error, with({:error, reason} <- failed, do: reason)}
      end
    end
  end

  defp maybe_recover_enoent(port, settings, reset_lines?, missing) do
    if usb_serial_port?(port) do
      candidates =
        try do
          enumerate_raw() |> attach_stable_links(stable_links())
        rescue
          _ -> []
        catch
          _, _ -> []
        end

      case match_replacement(port, fingerprint(port), candidates, active_devices()) do
        nil ->
          missing

        replacement ->
          case open_device(port, replacement, settings, reset_lines?) do
            {:ok, pid, opened_device} ->
              Logger.warning(
                "serial port #{port} disappeared (enoent); recovered on #{opened_device}"
              )

              track_open(pid, opened_device)
              record_fingerprint_for(port, opened_device, candidates)
              {:ok, pid}

            {:error, _reason} ->
              missing
          end
      end
    else
      missing
    end
  end

  defp record_fingerprint_for(logical_port, opened_device, preloaded \\ nil) do
    if usb_serial_port?(logical_port) or usb_serial_port?(opened_device) do
      entries =
        preloaded ||
          try do
            enumerate_raw() |> attach_stable_links(stable_links())
          rescue
            _ -> []
          catch
            _, _ -> []
          end

      case Enum.find(entries, &(Map.get(&1, :device, &1.port) == opened_device)) do
        nil -> :ok
        entry -> remember_fingerprint(logical_port, entry)
      end
    else
      :ok
    end
  end

  # A UART of its own, not linked to the caller (see the moduledoc), and
  # its keeper.
  defp start do
    case apply(library(), :start_link, []) do
      {:ok, pid} ->
        Process.unlink(pid)
        keep(self(), pid)
        {:ok, pid}

      {:error, reason} ->
        {:error, reason}

      other ->
        {:error, other}
    end
  end

  defp keep(owner, pid) do
    spawn(fn ->
      owner_ref = Process.monitor(owner)
      uart_ref = Process.monitor(pid)

      receive do
        {:DOWN, ^owner_ref, :process, _owner, _reason} ->
          untrack_open(pid)
          stop(pid)

        {:DOWN, ^uart_ref, :process, _pid, _reason} ->
          untrack_open(pid)
          :ok
      end
    end)
  end

  @doc """
  Cleanly toggles DTR/RTS before reasserting RTS on / DTR off, used when
  recovering a wedged serial line.
  """
  def toggle_lines(module, pid, port) do
    for {line, on?} <- [{:set_dtr, false}, {:set_rts, false}] do
      call(fn -> apply(module, line, [pid, on?]) end)
    end

    Process.sleep(@toggle_ms)
    power_line(module, pid, port)
  end

  @doc """
  Sets RTS on and DTR off on an open port, through `module` (`Circuits.UART` in
  life, a stand-in in the test). A refusal is logged and swallowed: a port
  that opened is better than a port that did not, even a stingy one. So is
  a UART that died or hung meanwhile - `open/2` looks at that next.
  """
  def power_line(module, pid, port) do
    for {name, line, on?} <- [{:dtr, :set_dtr, false}, {:rts, :set_rts, true}] do
      case call(fn -> apply(module, line, [pid, on?]) end) do
        :ok ->
          :ok

        other ->
          Logger.warning(
            "serial port #{port}: could not turn #{name} #{if on?, do: "on", else: "off"}: " <>
              inspect(other)
          )
      end
    end

    :ok
  end

  @doc """
  Writes `data`: `:ok`, or `{:error, reason}` - also when the UART is dead
  (`:closed`) or stuck (`:timeout`, `:port_timed_out`), which a driver
  takes for a line that went away (`Arkab.Transport.lost/1`). Only the
  exit of the call is turned into an answer: data that is not iodata
  still raises, in the caller, as the mistake it is.
  """
  @impl true
  def write(pid, data) do
    binary = IO.iodata_to_binary(data)
    call(fn -> apply(library(), :write, [pid, binary, @write_ms]) end)
  end

  # A call to the UART process, its exit turned into `{:error, reason}`.
  defp call(fun) do
    fun.()
  catch
    :exit, reason -> {:error, Arkab.Transport.exit_reason(reason)}
  end

  @doc """
  Lets go of the port: closed politely while the UART still answers (what
  was written last goes out before the helper lets go), then stopped - and
  killed if it will not stop. Never takes the caller with it, whatever
  state the UART is in.
  """
  @impl true
  def close(pid) do
    untrack_open(pid)
    if Process.alive?(pid), do: call(fn -> apply(library(), :close, [pid]) end)
    stop(pid)
  end

  defp stop(pid) do
    GenServer.stop(pid, :normal, @stop_ms)
  catch
    :exit, _reason ->
      Process.exit(pid, :kill)
      :ok
  end

  @impl true
  def message({:circuits_uart, _port, {:error, reason}}), do: {:error, reason}
  def message({:circuits_uart, _port, data}) when is_binary(data), do: {:data, data}
  def message(_other), do: nil
end
