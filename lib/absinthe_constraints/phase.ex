defmodule AbsintheConstraints.Phase do
  @moduledoc """
  Defines an Absinthe Document Phase that validates inputs against constraints defined by the `constraints` directive.

  Use add_to_pipeline/2 to add this phase to your Absinthe pipeline.
  """
  use Absinthe.Phase

  alias Absinthe.{Blueprint, Type}
  alias Absinthe.Blueprint.Input

  alias AbsintheConstraints.Validator

  def add_to_pipeline(pipeline, opts) do
    Absinthe.Pipeline.insert_before(
      pipeline,
      Absinthe.Phase.Document.Validation.Result,
      {__MODULE__, opts}
    )
  end

  @impl Absinthe.Phase
  def run(blueprint, _opts) do
    # We use postwalk instead of prewalk in order to append the location to errors in input object fields.
    {result, _cache} = Blueprint.postwalk(blueprint, %{}, &handle_node(&1, &2, blueprint))
    {:ok, result}
  end

  # Since Absinthe 1.14.2 a variable's value reaches each use as one `Input.Coerced` holding its
  # coerced data, instead of a tree of `Input.Object` and `Input.Field` nodes, so its data is
  # walked against the type at the use. A value that failed to coerce already has an error.
  defp handle_node(
         %{
           input_value: %{normalized: %Input.Coerced{} = coerced},
           schema_node: %{type: type, __private__: private}
         } = node,
         cache,
         blueprint
       ) do
    {nested, cache} = coerced_value_errors(coerced, type, cache, blueprint)

    {own, cache} =
      own_messages(coerced, type, Keyword.get(private, :constraints, []), cache, blueprint)

    {put_errors(node, Enum.map(own, &{node.name, &1}) ++ nested), cache}
  end

  # A variable can also be an item of a list written in the document.
  defp handle_node(
         %{input_value: %{normalized: %Input.List{} = list}, schema_node: %{type: type}} =
           node,
         cache,
         blueprint
       ) do
    {errors, cache} = list_errors(list, type, cache, blueprint)

    {put_errors(handle_node(node), errors), cache}
  end

  defp handle_node(node, cache, _blueprint), do: {handle_node(node), cache}

  # This matches: Absinthe.Blueprint.Input.Argument
  # We handle this node in order to append the location to errors in input field coming from query variables.
  # This also requires a postwalk, in order to first handle each input object field separately without the location,
  # and then append the location to every error that doesn't have one.
  defp handle_node(
         %{
           input_value: %{
             normalized: %Absinthe.Blueprint.Input.Object{fields: _}
           },
           source_location: source_location
         } = node
       ) do
    update_in(
      node,
      [
        Access.key(:input_value),
        Access.key(:normalized),
        Access.key(:fields),
        Access.all(),
        Access.key(:errors),
        Access.all(),
        Access.key(:locations)
      ],
      fn
        locations when is_nil(locations) or locations == [] ->
          locations ++ [source_location]

        locations ->
          locations
      end
    )
  end

  # Handles the same nodes as below but for Lists
  # TODO: We could also validate the items inside lists with other constraints.
  defp handle_node(
         %{
           input_value: %{normalized: %Absinthe.Blueprint.Input.List{items: value}},
           schema_node: %{__private__: private}
         } = node
       ),
       do: handle_node_value(node, value, private)

  # Handles the following nodes:
  # Absinthe.Blueprint.Input.Field
  # Absinthe.Blueprint.Input.Argument
  defp handle_node(
         %{
           input_value: %{normalized: %{value: value}},
           schema_node: %{__private__: private}
         } = node
       ),
       do: handle_node_value(node, value, private)

  # Handle all other nodes
  defp handle_node(node), do: node

  defp handle_node_value(node, value, private) do
    Keyword.get(private, :constraints, [])
    |> Enum.flat_map(&handle_constraint(&1, value, node))
    |> Enum.reduce(node, &Absinthe.Phase.put_error(&2, &1))
  end

  defp list_errors(%{items: items}, type, cache, blueprint) do
    item_type =
      case Type.unwrap_non_null(type) do
        %Type.List{of_type: item_type} -> item_type
        _type -> nil
      end

    Enum.flat_map_reduce(items, cache, &item_errors(&1.normalized, item_type, &2, blueprint))
  end

  defp item_errors(
         %Input.Coerced{} = coerced,
         type,
         cache,
         blueprint
       ),
       do: coerced_value_errors(coerced, type, cache, blueprint)

  defp item_errors(%Input.List{} = list, type, cache, blueprint),
    do: list_errors(list, type, cache, blueprint)

  defp item_errors(_value, _type, cache, _blueprint), do: {[], cache}

  # Absinthe coerces a variable once for each type it is used at, so a value used many times, or
  # put many times in a list, is walked once for each of them here too.
  defp coerced_value_errors(%{result: {:ok, data, _, _}} = coerced, type, cache, blueprint) do
    %{schema: schema, adapter: adapter} = blueprint

    cached(cache, {:nested, use_key(coerced, type, schema)}, fn ->
      coerced_errors(data, Type.expand(type, schema), schema, adapter)
    end)
  end

  defp coerced_value_errors(_coerced, _type, cache, _blueprint), do: {[], cache}

  defp own_messages(%{result: {:ok, data, _, _}} = coerced, type, constraints, cache, blueprint) do
    cached(cache, {:own, use_key(coerced, type, blueprint.schema), constraints}, fn ->
      constraint_messages(constraints, data)
    end)
  end

  defp own_messages(_coerced, _type, _constraints, cache, _blueprint), do: {[], cache}

  defp use_key(coerced, type, schema),
    do: {coerced.name, coerced.definition_location, Type.name(type, schema)}

  defp cached(cache, key, fun) do
    case cache do
      %{^key => value} ->
        {value, cache}

      _ ->
        value = fun.()
        {value, Map.put(cache, key, value)}
    end
  end

  defp put_errors(node, errors) do
    errors
    |> Enum.map(fn {name, message} -> error(name, message, node.source_location) end)
    |> Enum.reduce(node, &Absinthe.Phase.put_error(&2, &1))
  end

  defp coerced_errors(nil, _type, _schema, _adapter), do: []

  defp coerced_errors(data, %Type.NonNull{of_type: type}, schema, adapter),
    do: coerced_errors(data, type, schema, adapter)

  defp coerced_errors(items, %Type.List{of_type: type}, schema, adapter) when is_list(items),
    do: Enum.flat_map(items, &coerced_errors(&1, type, schema, adapter))

  defp coerced_errors(%{} = data, %Type.InputObject{fields: fields}, schema, adapter) do
    Enum.flat_map(fields, fn {identifier, field} ->
      field_errors(field, Map.get(data, identifier), schema, adapter)
    end)
  end

  defp coerced_errors(_data, _type, _schema, _adapter), do: []

  defp field_errors(field, value, schema, adapter) do
    name = adapter.to_external_name(field.name, :field)

    field.__private__
    |> Keyword.get(:constraints, [])
    |> constraint_messages(value)
    |> Enum.map(&{name, &1})
    |> Kernel.++(coerced_errors(value, Type.expand(field.type, schema), schema, adapter))
  end

  defp constraint_messages(_constraints, nil), do: []

  defp constraint_messages(constraints, value),
    do: Enum.flat_map(constraints, &Validator.handle_constraint(&1, value))

  defp error(name, message, source_location) do
    %Absinthe.Phase.Error{
      phase: __MODULE__,
      message: "\"#{name}\" #{message}",
      locations: List.wrap(source_location)
    }
  end

  defp handle_constraint(config, value, node) do
    Validator.handle_constraint(config, value)
    |> make_errors(node)
  end

  defp make_errors(error_messages, %{name: name, source_location: source_location}) do
    error_messages
    |> Enum.map(fn message ->
      %Absinthe.Phase.Error{
        phase: __MODULE__,
        message: "\"#{name}\" #{message}",
        locations: List.wrap(source_location)
      }
    end)
  end
end
