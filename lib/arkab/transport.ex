defmodule Arkab.Transport do
  @moduledoc """
  A serial line, as far as a driver needs one: open it, write to it, be sent
  what arrives.

  Behind a behaviour so that the DGT drivers do not care whether the bytes
  come from a real port (`Arkab.Transport.Uart`, the `circuits_uart`
  library) or from a stand-in (`Arkab.Transport.Fake`, an emulated board for
  the tests and for working without hardware) - and so that the application
  compiles and runs on a machine where the serial library was not built.

  What arrives comes as ordinary messages to the process that opened the
  line; `message/1` turns one into `{:data, binary}`, `{:error, reason}` or
  `nil` (not ours). A line whose handle is a process is also `watch/1`ed:
  that process dying is the line gone, said with `lost/1`.
  """

  @type handle :: term()

  @callback available?() :: boolean()
  @callback enumerate() :: [%{port: String.t(), description: String.t()}]
  @callback open(port :: String.t(), opts :: keyword()) :: {:ok, handle()} | {:error, term()}
  @callback write(handle(), iodata()) :: :ok | {:error, term()}
  @callback close(handle()) :: :ok
  @callback message(term()) :: {:data, binary()} | {:error, term()} | nil

  @doc "The transport a driver uses when it is not told which."
  def default, do: Application.get_env(:arkab, :transport, Arkab.Transport.Uart)

  @doc "Every serial port the machine offers, real ones first, then stand-ins."
  def ports do
    real = if Arkab.Transport.Uart.available?(), do: Arkab.Transport.Uart.enumerate(), else: []
    real ++ Arkab.Transport.Fake.enumerate()
  end

  @doc "Which transport a port name belongs to."
  def for_port("FAKE" <> _rest), do: Arkab.Transport.Fake
  def for_port(_real), do: default()

  # --- a line that went away -------------------------------------------------

  @doc """
  Watches an open line's process, when it has one: a monitor reference, or
  `nil`. Its `{:DOWN, ref, ...}` is the line gone - the UART is not linked
  to whoever opened it (`Arkab.Transport.Uart`), so this is how a driver
  hears of it before its next write does.
  """
  def watch(handle) when is_pid(handle), do: Process.monitor(handle)
  def watch(_handle), do: nil

  @doc """
  The reason a line's process stopped, or a call to it failed, in fewer
  shapes: `:closed` (it was not there), `:timeout` (it did not answer the
  call), `:port_timed_out` (its helper program did not answer it), or
  `{:stopped, reason}` - with `{:unhandled, message}` for the reason when it
  died of a message it has no clause for, so that the message is said.
  """
  def exit_reason({reason, {GenServer, :call, _args}}), do: exit_reason(reason)
  def exit_reason(reason) when reason in [:noproc, :normal, :shutdown], do: :closed
  def exit_reason({:shutdown, _}), do: :closed
  def exit_reason({:nodedown, _node}), do: :closed
  def exit_reason(:timeout), do: :timeout
  def exit_reason(:port_timed_out), do: :port_timed_out
  def exit_reason({:port_timed_out, stack}) when is_list(stack), do: :port_timed_out

  def exit_reason({:function_clause, [{_module, :handle_info, [message, _state], _where} | _]}),
    do: {:stopped, {:unhandled, message}}

  def exit_reason({:stopped, _} = already), do: already
  def exit_reason(reason), do: {:stopped, reason}

  @doc """
  A line that went away, for the board's owner and the log: `%{why:,
  detail:}`. `why` is `:gone` (the port said so: the cable or the adapter
  is out), `:not_answering` (the adapter, or the program between it and
  us, stopped answering) or `:stopped` (that program stopped). `detail` is
  what exactly, for whoever reads a log.
  """
  def lost(reason) do
    # An atom is the port's own word (`:eio`, `:enxio`), or one of ours.
    reason =
      if is_atom(reason) and reason not in [:noproc, :normal, :shutdown],
        do: reason,
        else: exit_reason(reason)

    %{why: why(reason), detail: detail(reason)}
  end

  defp why(reason) when reason in [:timeout, :port_timed_out, :eagain, :silent_bus],
    do: :not_answering

  defp why({:stopped, _}), do: :stopped
  defp why(_posix_or_closed), do: :gone

  defp detail(:port_timed_out), do: "its helper program did not answer in time (port_timed_out)"
  defp detail(:timeout), do: "it did not answer in time"
  defp detail(:silent_bus), do: "no bus response arrived before the silence timeout"
  defp detail(:closed), do: "it was gone already"

  defp detail({:stopped, {:unhandled, message}}),
    do: "the serial library stopped on a message it has no clause for: #{short(message)}"

  defp detail({:stopped, reason}), do: "the serial library stopped: #{short(reason)}"
  defp detail(reason), do: "the port said #{short(reason)}"

  defp short(term), do: inspect(term, limit: 8, printable_limit: 200)

  @doc """
  How long to wait before opening a line again, after `failures` in a row
  (lost, or would not open) since a board last answered on it: `base`,
  then twice, four times - and no more than four times, because at a
  hall somebody is standing at the table with the cable back in, waiting
  for the board to come back.
  """
  def retry_after(base, failures) when failures <= 1, do: base
  def retry_after(base, failures), do: base * min(Integer.pow(2, failures - 1), 4)

  @doc "What a lost line means, in a sentence: see `lost/1`."
  def words(:gone), do: "The serial port went away: the cable or the USB adapter is out."
  def words(:not_answering), do: "The serial adapter stopped answering."
  def words(:stopped), do: "The program that reads the serial port stopped."
end
