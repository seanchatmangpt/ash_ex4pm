defmodule AshEx4pm.Test.ReceiptedResource do
  @moduledoc """
  Real ETS-backed resource exercising `AshEx4pm.Changes.ReceiptedAction`:
  a consequential create (idempotency keyed by the `:request_id`
  argument), a consequential update (stale-subject target), a plain
  un-receipted update (used to make a subject stale), and an
  authority-free `:local` create.
  """
  use Ash.Resource,
    domain: AshEx4pm.Test.ReceiptedDomain,
    data_layer: Ash.DataLayer.Ets

  actions do
    defaults([:read, :destroy])

    create :create do
      accept([:label])
      argument(:request_id, :string)

      change(
        {AshEx4pm.Changes.ReceiptedAction,
         operation: :receipted_create, idempotency_key: :request_id}
      )
    end

    create :local_create do
      accept([:label])
      change({AshEx4pm.Changes.ReceiptedAction, operation: :local})
    end

    update :relabel do
      accept([:label])
      require_atomic?(false)
      change({AshEx4pm.Changes.ReceiptedAction, operation: :receipted_relabel})
    end

    update :touch do
      accept([:label])
    end
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:label, :string, public?: true)
  end
end

defmodule AshEx4pm.Test.ReadGatedResource do
  @moduledoc """
  Real ETS resource whose read policy requires `can_read` and whose writes
  require `can_write`, so a write-only actor cannot re-read its subject.
  """
  use Ash.Resource,
    domain: AshEx4pm.Test.ReceiptedDomain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer]

  actions do
    defaults([:read])

    create :create do
      primary?(true)
      accept([:label, :secret, :hidden_secret])
    end

    update :relabel do
      accept([:label])
      require_atomic?(false)
      change({AshEx4pm.Changes.ReceiptedAction, operation: :gated_relabel})
    end

    update :local_relabel do
      accept([:label])
      require_atomic?(false)
      change({AshEx4pm.Changes.ReceiptedAction, operation: :local})
    end

    update :strict_relabel do
      accept([:label])
      require_atomic?(false)

      change({AshEx4pm.Changes.ReceiptedAction, operation: :local, subject_unreadable: :refuse})
    end

    update :set_secret do
      accept([:secret])
      require_atomic?(false)
    end

    update :set_hidden_secret do
      accept([:hidden_secret])
      require_atomic?(false)
    end

    destroy :local_destroy do
      require_atomic?(false)
      change({AshEx4pm.Changes.ReceiptedAction, operation: :local})
    end
  end

  policies do
    policy action_type(:read) do
      authorize_if(actor_attribute_equals(:can_read, true))
    end

    policy action_type([:create, :update, :destroy]) do
      authorize_if(actor_attribute_equals(:can_write, true))
    end
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:label, :string, public?: true)
    attribute(:secret, :string, public?: true)
    attribute(:hidden_secret, :string, public?: false, sensitive?: true)
  end
end

defmodule AshEx4pm.Test.ReceiptedDomain do
  @moduledoc false
  use Ash.Domain, validate_config_inclusion?: false

  resources do
    resource(AshEx4pm.Test.ReceiptedResource)
    resource(AshEx4pm.Test.ReadGatedResource)
  end
end
