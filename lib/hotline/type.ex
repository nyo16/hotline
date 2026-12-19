defmodule Hotline.Type do
  @moduledoc """
  Macro for Telegram API type structs with automatic parsing.

  Usage:

      defmodule Hotline.Types.User do
        use Hotline.Type

        defstruct [:id, :is_bot, :first_name, extra: %{}]

        @type t :: %__MODULE__{
                id: integer(),
                is_bot: boolean(),
                first_name: String.t(),
                extra: Hotline.Type.extra()
              }
      end

  The `parse/1` function converts a raw map (with string keys) into the struct
  and applies nested type parsing via `parse_nested/1`. Keys the struct does not
  declare are kept, with their original string keys and raw values, in the
  `:extra` field, so fields added to the Bot API after this library was released
  are still reachable (for example `update.extra["business_message"]`). No atoms
  are created from payload keys.

  Every module that uses `Hotline.Type` must declare an `extra: %{}` struct field;
  compilation fails otherwise.

  Override `parse_nested/1` to return a map of `%{field_atom => parser_fn}` for
  fields that contain nested Hotline types.
  """

  @typedoc "Unknown top-level keys of a parsed object, with string keys and raw values."
  @type extra :: %{optional(String.t()) => term()}

  @callback parse(map() | nil) :: struct() | nil
  @callback parse_nested(map()) :: map()

  @doc false
  def apply_nested(nested, key, raw) do
    case Map.get(nested, key) do
      parser when is_function(parser, 1) and not is_nil(raw) -> parser.(raw)
      _ -> raw
    end
  end

  @doc false
  def __parse__(module, known, map) do
    nested = module.parse_nested(map)

    {struct, extra} =
      Enum.reduce(map, {module.__struct__(), %{}}, fn {key, raw}, {struct, extra} ->
        case known do
          %{^key => field} -> {%{struct | field => apply_nested(nested, field, raw)}, extra}
          %{} -> {struct, Map.put(extra, key, raw)}
        end
      end)

    %{struct | extra: extra}
  end

  defmacro __using__(_opts) do
    quote do
      @behaviour Hotline.Type
      @before_compile Hotline.Type

      @doc "Parse a list of raw maps."
      def parse_list(nil), do: []

      def parse_list(list) when is_list(list) do
        Enum.map(list, &parse/1)
      end

      @doc false
      def parse_nested(_map), do: %{}

      defoverridable parse_nested: 1
    end
  end

  @doc false
  defmacro __before_compile__(env) do
    struct = Macro.struct!(env.module, env)

    unless Map.has_key?(struct, :extra) do
      raise ArgumentError,
            "#{inspect(env.module)} uses Hotline.Type and must declare an `extra: %{}` struct field"
    end

    known =
      struct
      |> Map.drop([:__struct__, :extra])
      |> Map.keys()
      |> Map.new(&{Atom.to_string(&1), &1})

    quote do
      @doc "Parse a raw map into this type struct. Unknown keys are kept in `:extra`."
      def parse(nil), do: nil

      def parse(%{} = map) when not is_struct(map) do
        Hotline.Type.__parse__(__MODULE__, unquote(Macro.escape(known)), map)
      end
    end
  end
end
