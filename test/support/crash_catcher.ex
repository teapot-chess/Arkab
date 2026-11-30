defmodule Arkab.CrashCatcher do
  @moduledoc """
  A `:logger` handler at level `:error` that passes the events it gets to
  a test process, as `{:logged_error, event}` - what a crash page such as
  Alnasl's sees, after the primary filters. Only events logged by a
  process of Arkab's own (its drivers, the board attachments, the test
  stand-ins): another test's leftovers are not this test's business.
  `attach/0` adds it for the calling test and takes it away after.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  def attach do
    id = :"arkab_crash_catcher_#{System.unique_integer([:positive])}"
    :ok = :logger.add_handler(id, __MODULE__, %{level: :error, config: %{to: self()}})
    on_exit(fn -> :logger.remove_handler(id) end)
    id
  end

  @doc false
  # Runs in the process that logged.
  def log(event, %{config: %{to: pid}}) do
    if ours?(Process.get(:"$initial_call")), do: send(pid, {:logged_error, event})
  end

  defp ours?({Agent.Server, _function, _arity}), do: true
  defp ours?({module, _function, _arity}), do: String.starts_with?(inspect(module), "Arkab.")
  defp ours?(_other), do: false
end
