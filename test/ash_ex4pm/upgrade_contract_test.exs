defmodule AshEx4pm.UpgradeContractTest do
  # Pins the ex4pm v26.10.1 behaviours ash_ex4pm depends on, against the real
  # dependency (no doubles). Shares the global Evidence.Store, so not async.
  use ExUnit.Case, async: false

  alias AshEx4pm.Test.Order

  test "ex4pm 26.10.1 has removed the Beam4pm engine and ash_ex4pm has no generated delegate" do
    refute Code.ensure_loaded?(Ex4pm.Engine.Beam4pm)
    refute Code.ensure_loaded?(AshEx4pm.Ferroplan)
  end

  @ex4pm_path Path.expand("../ex4pm", File.cwd!())
  # sha256 over sorted {relpath, bytes} of ../ex4pm: mix.exs + lib/** + priv/**
  @ex4pm_tree_sha256 "ab247be443704ba4f5f6a4170635c7f6ce05ad5065632338c0814e173ae2bdd0"

  defp tree_digest(root) do
    globbed =
      root
      |> Path.join("{lib,priv}/**/*")
      |> Path.wildcard(match_dot: true)
      |> Enum.map(&Path.relative_to(&1, root))

    (["mix.exs"] ++ globbed)
    |> Enum.filter(&File.regular?(Path.join(root, &1)))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.reduce(:crypto.hash_init(:sha256), fn rel, acc ->
      :crypto.hash_update(acc, [rel, 0, File.read!(Path.join(root, rel)), 0])
    end)
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  test "release 26.11.10 contract: @version, exact ex4pm pin, path-dep digest, changelog entry" do
    mix_exs = File.read!("mix.exs")

    assert mix_exs =~ ~s(@version "26.11.10")
    assert mix_exs =~ ~s({:ex4pm, "== 26.11.10", path: "../ex4pm", override: true})

    # A path dep cannot carry a Hex checksum; a stale hex line would be a false claim.
    refute File.read!("mix.lock") =~ ~s("ex4pm":)

    # Replacement for the lock checksum: declared + loaded version and a content
    # digest of the tree actually compiled.
    assert File.read!(Path.join(@ex4pm_path, "mix.exs")) =~ ~s(@version "26.11.10")
    assert Application.spec(:ex4pm, :vsn) == ~c"26.11.10"
    assert tree_digest(@ex4pm_path) == @ex4pm_tree_sha256

    assert File.read!("CHANGELOG.md") =~ "## [26.11.10] - 2026-11-25"
  end

  test "re-ingesting a byte-identical envelope is ignored with the original receipt hash" do
    {:ok, order} =
      Order |> Ash.Changeset.for_create(:create, %{status: :pending}) |> Ash.create()

    activity = %AshEx4pm.Activity{name: :upgrade_dedup_probe, on: :create, resource: Order}

    notification = %Ash.Notifier.Notification{
      resource: Order,
      action: %{name: :create, type: :create},
      data: order,
      changeset: nil
    }

    envelope = AshEx4pm.Notifier.build_envelope(activity, notification)

    assert {:ok, %{status: :ingested}} = Ex4pm.Stream.Ingest.ingest_envelope(envelope)

    assert {:ok, %{status: :duplicate_ignored, original_receipt_hash: hash}} =
             Ex4pm.Stream.Ingest.ingest_envelope(envelope)

    assert is_binary(hash)
  end

  test "a negative sequence is still refused :invalid_sequence" do
    envelope = %{
      "schema" => "ash_ex4pm/1",
      "producer" => %{"agent_id" => "ash_ex4pm", "runtime" => "beam"},
      "sequence" => -1,
      "objects" => %{},
      "events" => []
    }

    assert {:error, %Ex4pm.Refusal{code: :invalid_sequence}} =
             Ex4pm.Stream.Ingest.ingest_envelope(envelope)
  end
end
