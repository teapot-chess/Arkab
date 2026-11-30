defmodule Arkab.FakeUart.Line do
  @moduledoc """
  The serial line behind `Arkab.FakeUart`: the device on it (`{module,
  state}`, as `Arkab.Transport.Fake` has it), which UART has it open, and
  whether the cable is in. It outlives the UARTs, as a board outlives the
  program reading it.
  """

  use GenServer

  def start_link(opts) do
    port = Keyword.fetch!(opts, :port)
    GenServer.start_link(__MODULE__, opts, name: {:global, {__MODULE__, port}})
  end

  def child_spec(opts),
    do: %{id: {__MODULE__, Keyword.fetch!(opts, :port)}, start: {__MODULE__, :start_link, [opts]}}

  defp via(port), do: {:global, {__MODULE__, port}}

  def attach(port, uart) do
    case :global.whereis_name({__MODULE__, port}) do
      :undefined -> {:error, :enoent}
      _pid -> GenServer.call(via(port), {:attach, uart})
    end
  end

  def detach(port, uart), do: GenServer.cast(via(port), {:detach, uart})
  # A line that is gone (the test is over) is a cable that is out.
  def write(port, bytes) do
    GenServer.call(via(port), {:write, bytes})
  catch
    :exit, _gone -> {:error, :eio}
  end

  def uart(port), do: GenServer.call(via(port), :uart)
  def set(port, key, value), do: GenServer.call(via(port), {:set, key, value})

  @doc "Runs `fun` on the device (`fn state -> {bytes, state} end`); the bytes go out if anybody listens."
  def update(port, fun), do: GenServer.call(via(port), {:update, fun})

  @doc "The cable out: the UART that has it says `{:error, :eio}`, and it will not open."
  def unplug(port), do: GenServer.call(via(port), :unplug)
  def replug(port), do: set(port, :plugged?, true)

  @impl true
  def init(opts) do
    {module, device} = Keyword.fetch!(opts, :device)
    {:ok, %{module: module, device: device, uart: nil, plugged?: true, mode: nil}}
  end

  @impl true
  def handle_call({:attach, _uart}, _from, %{plugged?: false} = s),
    do: {:reply, {:error, :enoent}, s}

  def handle_call({:attach, uart}, _from, s), do: {:reply, :ok, %{s | uart: uart}}
  def handle_call(:uart, _from, s), do: {:reply, s.uart, s}
  def handle_call({:set, key, value}, _from, s), do: {:reply, :ok, Map.put(s, key, value)}

  def handle_call({:write, _bytes}, _from, %{plugged?: false} = s),
    do: {:reply, {:error, :eio}, s}

  def handle_call({:write, _bytes}, _from, %{mode: {:hang, ms}} = s),
    do: {:reply, {:hang, ms}, %{s | mode: nil}}

  def handle_call({:write, bytes}, _from, s) do
    {reply, device} = s.module.handle(s.device, bytes)
    {:reply, {:ok, reply}, %{s | device: device}}
  end

  def handle_call({:update, fun}, _from, s) do
    {bytes, device} = fun.(s.device)

    if s.plugged? and is_pid(s.uart) and is_binary(bytes) and bytes != "",
      do: send(s.uart, {:line, bytes})

    {:reply, :ok, %{s | device: device}}
  end

  def handle_call(:unplug, _from, s) do
    if s.uart, do: send(s.uart, {:line, {:error, :eio}})
    {:reply, :ok, %{s | plugged?: false, uart: nil}}
  end

  @impl true
  def handle_cast({:detach, uart}, %{uart: uart} = s), do: {:noreply, %{s | uart: nil}}
  def handle_cast({:detach, _other}, s), do: {:noreply, s}
end
