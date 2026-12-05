defmodule AshEx4pm.Evidence.ProcessEvidence do
  @moduledoc """
  Process evidence: events of a workflow run, a pure OCEL 2.0 JSON export and a
  tamper-evident content digest. Rendered by packs/ash-ex4pm-evidence-pack from
  the Emitter row for the consumer's own `AshEx4pm.EngineRun` Ash resource
  (`conform` action). No producer module is embedded.
  """

  defmodule Event do
    @moduledoc "One process-evidence event: activity over qualified objects, bound to a subject."
    @enforce_keys [:id, :activity, :timestamp]
    defstruct id: nil,
              activity: nil,
              timestamp: nil,
              objects: [],
              attributes: %{},
              subject_id: nil

    @type object :: {String.t(), String.t(), String.t()}
    @type t :: %__MODULE__{
            id: String.t(),
            activity: String.t(),
            timestamp: DateTime.t(),
            objects: [object()],
            attributes: map(),
            subject_id: String.t() | nil
          }
  end

  @callback events(receipt :: map(), subject :: map(), opts :: keyword()) :: [Event.t()]
  @callback export([Event.t()], :ocel2_json) :: {:ok, String.t()} | {:error, map()}

  @doc """
  Turn a receipt plus subject into events: an `attempted`/`succeeded` pair per task
  (`failed` instead of `succeeded` for `opts[:failed_task]` or when the receipt did
  not succeed; tasks after a failure are not attempted).

  Options: `:tasks` (list of maps/structs with `:id` and `:capability`; default `[]`),
  `:realizations` (task id => term), `:run_prefix` (default "run:").
  """
  @spec events_from_receipt(map(), map(), keyword()) :: [Event.t()]
  def events_from_receipt(receipt, subject, opts \\ []) do
    tasks = Keyword.get(opts, :tasks, [])
    reals = Keyword.get(opts, :realizations, %{})
    failed = Keyword.get(opts, :failed_task)
    run_prefix = Keyword.get(opts, :run_prefix, "run:")
    run = run_prefix <> run_id(receipt)
    sid = Map.get(subject, :id)
    status = Map.get(receipt, :status)
    ok? = status == :succeeded

    {evs, _} =
      Enum.reduce(tasks, {[], false}, fn t, {acc, dead?} ->
        if dead? do
          {acc, true}
        else
          id = to_string(Map.get(t, :id))
          cap = to_string(Map.get(t, :capability))
          real = to_string(Map.get(reals, t.id) || Map.get(reals, id) || "unrealized:" <> id)

          objs = [
            {"WorkflowRun", run, "run"},
            {"Capability", "cap:" <> cap, "capability"},
            {"Realization", "real:" <> real, "realization"}
          ]

          failed_here? = failed != nil and to_string(failed) == id
          base = %{task: id, status: to_string(status)}
          ts = Map.get(receipt, :started_at)

          att = ev("#{run}/#{id}/attempted", "task_attempted", ts, objs, base, sid)

          {last, dead} =
            cond do
              failed_here? ->
                {ev("#{run}/#{id}/failed", "task_failed", finished_at(receipt), objs, base, sid),
                 true}

              ok? ->
                {ev(
                   "#{run}/#{id}/succeeded",
                   "task_succeeded",
                   finished_at(receipt),
                   objs,
                   base,
                   sid
                 ), false}

              true ->
                {nil, false}
            end

          {acc ++ [att] ++ List.wrap(last), dead}
        end
      end)

    evs
  end

  defp run_id(receipt) do
    case Map.get(receipt, :run_id) do
      nil -> "unknown"
      id -> to_string(id)
    end
  end

  defp finished_at(receipt), do: Map.get(receipt, :finished_at) || Map.get(receipt, :started_at)

  defp ev(id, act, ts, objs, attrs, sid),
    do: %Event{
      id: id,
      activity: act,
      timestamp: ts,
      objects: objs,
      attributes: attrs,
      subject_id: sid
    }

  @doc "Pure OCEL 2.0 JSON export (objectTypes/eventTypes/objects/events)."
  @spec export([Event.t()], :ocel2_json) :: {:ok, String.t()} | {:error, map()}
  def export(events, :ocel2_json) when is_list(events) do
    # The engine-owned Writer is total over an EventLog (it returns {:ok, json}).
    {:ok, json} = events |> to_event_log() |> Ex4pm.OCEL.Writer.encode()
    {:ok, json}
  end

  def export(_events, format), do: {:error, %{reason: :unsupported_format, format: format}}

  # Project evidence events onto the canonical Ex4pm.EventLog IR; the Writer owns the wire shape.
  defp to_event_log(events) do
    objects =
      events
      |> Enum.flat_map(& &1.objects)
      |> Map.new(fn {type, id, _q} -> {id, %Ex4pm.ObjectRef{id: id, type: type}} end)

    ir_events =
      Enum.map(events, fn e ->
        %Ex4pm.Event{
          id: e.id,
          activity: e.activity,
          timestamp: iso(e.timestamp),
          object_ids: Enum.map(e.objects, fn {_t, id, _q} -> id end),
          relationships:
            Enum.map(e.objects, fn {_t, id, q} ->
              %Ex4pm.EventRelationship{object_id: id, qualifier: q}
            end),
          attributes: Map.put(e.attributes, :subject_id, e.subject_id)
        }
      end)

    %Ex4pm.EventLog{
      events: ir_events,
      objects: objects,
      subject: Ex4pm.Subject.new(:event_log, %{events: ir_events, objects: objects}),
      source_format: :ocel_v2
    }
  end

  defp iso(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp iso(other), do: to_string(other)

  @doc """
  Tamper-evident content digest over the evidence: sha256 over the canonical
  JSON (map keys sorted, atoms/tuples/datetimes normalized) of every field of
  each event (id, activity, timestamp, objects, attributes, subject_id). Any
  change to any event field flips the digest; map key order does not.
  """
  @spec digest([Event.t()]) :: String.t()
  def digest(events) when is_list(events) do
    events
    |> Enum.map(&canonical/1)
    |> Jason.encode!()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  # Injective canonical form: every value is a type-tagged JSON array, so terms
  # of different types (:ok vs "ok", {"a","b"} vs ["a","b"], %{a: 1} vs
  # [[:a, 1]]) never collide. Maps become key-sorted lists of [key, value]
  # pairs (keys tagged too) so encoding is order-independent. Terms with no
  # stable content (pids, refs, funs, ports, improper lists) raise.
  @time_structs [DateTime, Date, Time, NaiveDateTime]

  defp canonical(nil), do: ["z"]
  defp canonical(bool) when is_boolean(bool), do: ["o", bool]
  defp canonical(atom) when is_atom(atom), do: ["a", Atom.to_string(atom)]
  defp canonical(int) when is_integer(int), do: ["i", int]
  defp canonical(float) when is_float(float), do: ["f", float]

  defp canonical(bin) when is_binary(bin) do
    if String.valid?(bin), do: ["s", bin], else: ["b", Base.encode64(bin)]
  end

  defp canonical(%mod{} = struct) when mod in @time_structs,
    do: ["S", Atom.to_string(mod), mod.to_iso8601(struct)]

  defp canonical(%mod{} = struct),
    do: ["S", Atom.to_string(mod), canonical(Map.from_struct(struct))]

  defp canonical(map) when is_map(map) do
    pairs =
      map
      |> Enum.map(fn {k, v} -> [canonical(k), canonical(v)] end)
      |> Enum.sort_by(&hd/1)

    ["m" | pairs]
  end

  defp canonical(tuple) when is_tuple(tuple),
    do: ["t" | tuple |> Tuple.to_list() |> Enum.map(&canonical/1)]

  defp canonical(list) when is_list(list) do
    if proper_list?(list),
      do: ["l" | Enum.map(list, &canonical/1)],
      else: raise(ArgumentError, "process evidence digest: improper list is not canonicalizable")
  end

  defp canonical(other) do
    raise ArgumentError,
          "process evidence digest: #{type_name(other)} is not canonicalizable"
  end

  defp proper_list?([]), do: true
  defp proper_list?([_ | tail]), do: proper_list?(tail)
  defp proper_list?(_), do: false

  defp type_name(term) when is_pid(term), do: "pid"
  defp type_name(term) when is_reference(term), do: "reference"
  defp type_name(term) when is_function(term), do: "function"
  defp type_name(term) when is_port(term), do: "port"
  defp type_name(term) when is_bitstring(term), do: "bitstring"
end
