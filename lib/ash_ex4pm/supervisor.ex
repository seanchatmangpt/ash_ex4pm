defmodule AshEx4pm.Supervisor do
  @moduledoc """
  Supervision subtree for ash_ex4pm's stateful processes. ash_ex4pm ships no
  OTP application callback (`mod:`), so a consumer adds this to its own tree:

      children = [
        # ...
        {AshEx4pm.Supervisor, receipt_store: [], realtime_bridge: [capacity: 5_000]}
      ]

  Children (`:one_for_one`):

    * `AshEx4pm.ReceiptStore.Ets` -- idempotency ledger used by
      `AshEx4pm.Changes.ReceiptedAction`
    * `AshEx4pm.Evidence.RealtimeBridge` -- bounded evidence ring buffer

  Options: `:receipt_store` and `:realtime_bridge` are keyword lists passed to
  the respective `start_link/1`; pass `false` to omit a child. `:name`
  (default `AshEx4pm.Supervisor`) names the supervisor.
  """
  use Supervisor

  def start_link(opts \\ []) do
    Supervisor.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @impl true
  def init(opts) do
    children =
      [
        child(AshEx4pm.ReceiptStore.Ets, Keyword.get(opts, :receipt_store, [])),
        child(AshEx4pm.Evidence.RealtimeBridge, Keyword.get(opts, :realtime_bridge, []))
      ]
      |> Enum.reject(&is_nil/1)

    Supervisor.init(children, strategy: :one_for_one)
  end

  defp child(_module, false), do: nil
  defp child(module, child_opts), do: {module, child_opts}
end
