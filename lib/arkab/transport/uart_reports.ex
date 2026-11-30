defmodule Arkab.Transport.UartReports do
  @moduledoc """
  The serial library's two known ways of giving up, logged as what they
  are: a warning that a line went away, not a crash.

  A `Circuits.UART` process dies when its helper program does not answer
  in time (`:port_timed_out`), and when that helper's port sends it a
  message it has no clause for (a `FunctionClauseError` in its
  `handle_info/2`; see `Arkab.Transport.Uart`). Both are an adapter that
  was pulled, wedged or reset, and both used to be crash reports - three
  rows on a hall's crash page for one bad USB cable, 2026-11-29. The board
  is not lost over it: its driver hears of it (`Arkab.Transport.watch/1`),
  says so, and opens the port again.

  This is a `:logger` primary filter, added the first time a port is
  opened. It looks only at error reports from a process of the serial
  library (by the call it was started with), and only at those two
  reasons, and then only at a `FunctionClauseError` on a message from a
  port. It turns such a report into a warning that says the same thing in
  a sentence, with the port and the message in it, and leaves out the
  crash. Any other death of the library's process, and every report from
  every other process, goes through untouched.
  """

  @id :arkab_uart_reports

  @doc "Adds the filter, once."
  def install do
    case :logger.add_primary_filter(@id, {&__MODULE__.filter/2, nil}) do
      :ok -> :ok
      {:error, {:already_exist, _}} -> :ok
      {:error, _other} -> :ok
    end
  end

  @doc "Removes it again (the tests)."
  def uninstall, do: :logger.remove_primary_filter(@id)

  @doc false
  # The `:logger` filter. It runs in the process that logs, which for a
  # GenServer's last words is the GenServer itself: what it was started
  # with is in its own dictionary.
  def filter(%{level: level} = event, _extra)
      when level in [:error, :critical, :alert, :emergency] do
    library = Arkab.Transport.Uart.library()

    with {^library, :init, 1} <- Process.get(:"$initial_call"),
         {:ok, reason} <- known(event, library) do
      %{
        event
        | level: :warning,
          msg: {:string, sentence(event, reason)},
          meta: Map.delete(event.meta, :crash_reason)
      }
    else
      _other -> :ignore
    end
  end

  def filter(_event, _extra), do: :ignore

  # The reason, if it is one of the two. As the report comes from
  # gen_server or proc_lib, and as Elixir's translator has it when it got
  # there first (`crash_reason`).
  defp known(event, library) do
    event
    |> reasons()
    |> Enum.find_value(:unknown, fn reason ->
      case classify(reason, library) do
        nil -> nil
        known -> {:ok, known}
      end
    end)
  end

  defp reasons(%{msg: msg, meta: meta}) do
    from_report =
      case msg do
        {:report, %{label: {:gen_server, :terminate}, reason: reason}} ->
          [reason]

        {:report, %{label: {:proc_lib, :crash}, report: [info | _]}} when is_list(info) ->
          case info[:error_info] do
            {_kind, reason, _stack} -> [reason]
            _other -> []
          end

        _other ->
          []
      end

    case meta[:crash_reason] do
      nil -> from_report
      crash -> from_report ++ [crash]
    end
  end

  defp classify(:port_timed_out, _library), do: :port_timed_out
  defp classify({:port_timed_out, stack}, _library) when is_list(stack), do: :port_timed_out

  defp classify({:function_clause, stack}, library), do: unhandled(stack, library)

  defp classify({%FunctionClauseError{module: library, function: :handle_info}, stack}, library),
    do: unhandled(stack, library)

  defp classify(_other, _library), do: nil

  # Only a message from a port: anything else sent to the library's
  # process that it cannot take is somebody's mistake, and stays a crash.
  defp unhandled(
         [{library, :handle_info, [{port, _said} = message, _state], _where} | _],
         library
       )
       when is_port(port),
       do: {:unhandled, message}

  defp unhandled(_stack, _library), do: nil

  defp sentence(event, reason) do
    where =
      case event.msg do
        {:report, %{state: %{name: name}}} when is_binary(name) -> "serial port #{name}"
        _other -> "a serial port"
      end

    "#{where}: the serial library's process stopped - " <>
      "#{Arkab.Transport.lost(reason).detail}. Taken for a line that went away: " <>
      "the board's driver opens the port again."
  end
end
