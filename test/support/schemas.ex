defmodule Hydronite.Test.Item do
  @moduledoc false

  use Ecto.Schema

  @type t :: %__MODULE__{
          id: integer() | nil,
          name: String.t() | nil,
          label: String.t() | nil,
          secret: String.t() | nil,
          ignored_note: String.t() | nil,
          count: integer(),
          tags: list(String.t()),
          metadata: %{optional(String.t()) => term()}
        }

  schema "items" do
    field(:name, :string)
    field(:label, :string)
    field(:secret, :string)
    field(:ignored_note, :string)
    field(:count, :integer, default: 0)
    field(:tags, {:array, :string}, default: [])
    field(:metadata, :map, default: %{})
  end
end

defmodule Hydronite.Test.CompositeItem do
  @moduledoc false

  use Ecto.Schema

  @schema_prefix "custom_app"
  @primary_key false

  @type t :: %__MODULE__{
          tenant_key: String.t() | nil,
          code: integer() | nil,
          label: String.t() | nil
        }

  schema "composite_items" do
    field(:tenant_key, :string, primary_key: true)
    field(:code, :integer, primary_key: true)
    field(:label, :string)
  end
end

defmodule Hydronite.Test.NoPkItem do
  @moduledoc false

  use Ecto.Schema

  @primary_key false

  @type t :: %__MODULE__{
          label: String.t() | nil
        }

  schema "no_pk_items" do
    field(:label, :string)
  end
end

defmodule Hydronite.Test.IgnoredItem do
  @moduledoc false

  use Ecto.Schema

  @type t :: %__MODULE__{
          id: integer() | nil,
          label: String.t() | nil
        }

  schema "ignored_items" do
    field(:label, :string)
  end
end

defmodule Hydronite.Test.AltItem do
  @moduledoc false

  use Ecto.Schema

  @type t :: %__MODULE__{
          id: integer() | nil,
          title: String.t() | nil,
          secret: String.t() | nil,
          note: String.t() | nil
        }

  schema "alt_items" do
    field(:title, :string)
    field(:secret, :string)
    field(:note, :string)
  end
end

defmodule Hydronite.Test.ParentItem do
  @moduledoc false

  use Ecto.Schema

  @type t :: %__MODULE__{
          id: integer() | nil,
          name: String.t() | nil
        }

  schema "parent_items" do
    field(:name, :string)
  end
end

defmodule Hydronite.Test.ChildItem do
  @moduledoc false

  use Ecto.Schema

  alias Hydronite.Test.ParentItem

  @type t :: %__MODULE__{
          id: integer() | nil,
          parent_item_id: integer() | nil,
          parent_item: Ecto.Association.NotLoaded.t() | ParentItem.t() | nil,
          label: String.t() | nil
        }

  schema "child_items" do
    field(:label, :string)
    belongs_to(:parent_item, ParentItem)
  end
end

defmodule Hydronite.Test.UniqueItem do
  @moduledoc false

  use Ecto.Schema

  @type t :: %__MODULE__{
          id: integer() | nil,
          code: String.t() | nil
        }

  schema "unique_items" do
    field(:code, :string)
  end
end
