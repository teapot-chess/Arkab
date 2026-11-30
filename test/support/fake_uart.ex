defmodule Arkab.FakeUart do
  @moduledoc """
  Stands in for `Circuits.UART` (`config :arkab, :uart_library`), so that
  `Arkab.Transport.Uart` itself is what the tests drive - and dies the way
  the library dies on a hall's Pi (2026-11-29):

  - `hang/2`: the next write is not answered, and the process exits with
    `:port_timed_out` after `ms`, as `call_port/4` does;
  - `helper_exit/1`: the process is sent what a port whose helper program
    exited sends, `{port, {:exit_status, 1}}`, and like the library it
    has no clause for it;
  - `kill/1`: it is simply gone.

  Same functions, same `{:circuits_uart, name, data}` messages, and the
  same `handle_info/2` blind spot. Behind it is a line, `Arkab.FakeUart.Line`,
  with a device on it (`Arkab.Dgt.Emulator`) that outlives every UART
  opened on it: what the board writes down while nobody reads it is there
  when the port is opened again.
  """

  use GenServer

  alias Arkab.FakeUart.Line

  # --- what Circuits.UART offers -----------------------------------------------

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, [], opts)
  def stop(pid), do: GenServer.stop(pid)
  def enumerate, do: %{}

  def open(pid, name, opts \\ []), do: GenServer.call(pid, {:open, name, opts})
  def close(pid), do: GenServer.call(pid, :close)

  def write(pid, data, timeout \\ 5000),
    do: GenServer.call(pid, {:write, data, timeout}, timeout + 500)

  def set_dtr(pid, on?) when is_boolean(on?), do: GenServer.call(pid, {:line, :dtr, on?})
  def set_rts(pid, on?) when is_boolean(on?), do: GenServer.call(pid, {:line, :rts, on?})

  # --- what the tests do to it -------------------------------------------------

  @doc "The UART that has `name` open now, or nil."
  def uart(name), do: Line.uart(name)

  @doc "Its next write hangs `ms`, then the process exits with `:port_timed_out`."
  def hang(name, ms), do: Line.set(name, :mode, {:hang, ms})

  @doc "Its helper program exits: a message the process has no clause for."
  def helper_exit(name) do
    uart = uart(name)
    send(uart, {hd(Port.list()), {:exit_status, 1}})
    uart
  end

  @doc "It is gone, without a word."
  def kill(name) do
    uart = uart(name)
    Process.exit(uart, :kill)
    uart
  end

  # --- the process -------------------------------------------------------------

  @impl true
  def init([]), do: {:ok, %{name: nil, controller: nil}}

  @impl true
  def handle_call({:open, name, _opts}, {from, _tag}, state) do
    case Line.attach(name, self()) do
      :ok -> {:reply, :ok, %{state | name: name, controller: from}}
      error -> {:reply, error, state}
    end
  end

  def handle_call(:close, _from, state) do
    if state.name, do: Line.detach(state.name, self())
    {:reply, :ok, %{state | name: :closed, controller: nil}}
  end

  def handle_call({:line, _which, _on?}, _from, state), do: {:reply, :ok, state}

  def handle_call({:write, _data, _timeout}, _from, %{name: name} = state)
      when not is_binary(name),
      do: {:reply, {:error, :ebadf}, state}

  def handle_call({:write, data, _timeout}, _from, state) do
    case Line.write(state.name, IO.iodata_to_binary(data)) do
      {:ok, reply} ->
        deliver(state, reply)
        {:reply, :ok, state}

      {:hang, ms} ->
        # What `call_port/4` does when the helper does not answer.
        Process.sleep(ms)
        exit(:port_timed_out)

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  # Only what the library has clauses for, and nothing else: a message
  # from the line, and a framing timer.
  @impl true
  def handle_info({:line, said}, state) do
    if state.controller, do: send(state.controller, {:circuits_uart, state.name, said})
    {:noreply, state}
  end

  def handle_info(:rx_framing_timed_out, state), do: {:noreply, state}

  defp deliver(state, list) when is_list(list), do: Enum.each(list, &deliver(state, &1))

  defp deliver(_state, {:after, ms, bytes}) when byte_size(bytes) > 0,
    do: Process.send_after(self(), {:line, bytes}, ms)

  defp deliver(state, bytes) when is_binary(bytes) and byte_size(bytes) > 0,
    do: send(state.controller, {:circuits_uart, state.name, bytes})

  defp deliver(_state, _nothing), do: :ok
end
