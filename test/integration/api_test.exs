defmodule AbsintheConstraints.Integration.APITest do
  use ExUnit.Case, async: true

  describe "constraints should validate API inputs" do
    defmodule TestSchema do
      use Absinthe.Schema

      @prototype_schema AbsintheConstraints.Directive

      input_object :input_object do
        field(:id, :string, directives: [constraints: [format: "uuid"]])
        field(:nested, :input_object)
        field(:items, list_of(non_null(:input_object)), directives: [constraints: [max_items: 1]])
        field(:snake_name, :string, directives: [constraints: [max_length: 3]])
      end

      query do
        field :test, non_null(:string) do
          arg(:list, non_null(list_of(non_null(:integer))),
            directives: [constraints: [min_items: 2]]
          )

          arg(:number, :integer, directives: [constraints: [min: 2]])

          arg(:regex_field, non_null(:string),
            directives: [constraints: [pattern: "^[A-Z][0-9a-z]*$"]]
          )

          resolve(fn _, _ -> {:ok, "test_result"} end)
        end
      end

      mutation do
        field(:do_something, :string) do
          arg(:id, non_null(:string), directives: [constraints: [format: "uuid"]])
          arg(:id_obj, non_null(:input_object))

          resolve(fn _, _ -> {:ok, "ok"} end)
        end
      end

      def run_query(query, variables \\ %{}),
        do:
          Absinthe.run(
            query,
            __MODULE__,
            variables: variables,
            pipeline_modifier: &AbsintheConstraints.Phase.add_to_pipeline/2
          )
    end

    test "should return success on valid query arguments" do
      assert {:ok, %{data: %{"test" => "test_result"}}} ==
               TestSchema.run_query("{ test(list: [1, 3], number: 5, regexField: \"A123aa\") }")
    end

    test "should return errors on invalid query arguments" do
      assert {:ok,
              %{
                errors: [
                  %{
                    message: "\"list\" must have at least 2 items",
                    locations: [%{line: 1, column: 8}]
                  },
                  %{
                    message: "\"number\" must be greater than or equal to 2",
                    locations: [%{line: 1, column: 19}]
                  },
                  %{
                    message: "\"regexField\" must match regular expression `^[A-Z][0-9a-z]*$`",
                    locations: [%{line: 1, column: 30}]
                  }
                ]
              }} ==
               TestSchema.run_query("{ test(list: [1], number: 1, regexField: \"invalid\") }")
    end

    test "should return errors on valid mutation arguments" do
      assert {:ok, %{data: %{"do_something" => "ok"}}} ==
               TestSchema.run_query(
                 "mutation { do_something(id: \"6C20BCCA-9396-452B-99AB-F2C168CA7A58\", id_obj: {id: \"52316597-7194-4ABE-8152-B43C0E6CD43E\"}) }"
               )
    end

    test "should return errors on invalid mutation arguments" do
      assert {:ok,
              %{
                errors: [
                  %{message: "\"id\" must be a valid UUID", locations: [%{line: 1, column: 25}]},
                  %{message: "\"id\" must be a valid UUID", locations: [%{line: 1, column: 46}]}
                ]
              }} ==
               TestSchema.run_query(
                 "mutation { do_something(id: \"asdf\", id_obj: {id: \"123\"}) }"
               )
    end
  end

  describe "constraints should validate inputs given as variables" do
    alias AbsintheConstraints.Integration.APITest.TestSchema

    @mutation "mutation($id: String!, $obj: InputObject!) { do_something(id: $id, id_obj: $obj) }"
    @uuid "6C20BCCA-9396-452B-99AB-F2C168CA7A58"

    test "accepts valid values" do
      assert {:ok, %{data: %{"do_something" => "ok"}}} ==
               TestSchema.run_query(@mutation, %{
                 "id" => @uuid,
                 "obj" => %{
                   "id" => @uuid,
                   "nested" => %{"id" => @uuid},
                   "items" => [%{"id" => @uuid}]
                 }
               })
    end

    test "rejects an invalid argument and invalid input object fields" do
      assert {:ok, %{errors: errors}} =
               TestSchema.run_query(@mutation, %{
                 "id" => "asdf",
                 "obj" => %{
                   "id" => "1",
                   "snakeName" => "toolong",
                   "items" => [%{"id" => @uuid}, %{"id" => @uuid}]
                 }
               })

      assert Enum.sort(errors) ==
               Enum.sort([
                 %{message: "\"id\" must be a valid UUID", locations: [%{line: 1, column: 59}]},
                 %{message: "\"id\" must be a valid UUID", locations: [%{line: 1, column: 68}]},
                 %{
                   message: "\"snakeName\" must be no more than 3 characters in length",
                   locations: [%{line: 1, column: 68}]
                 },
                 %{
                   message: "\"items\" must have no more than 1 items",
                   locations: [%{line: 1, column: 68}]
                 }
               ])
    end

    test "rejects an invalid field of a nested input object" do
      assert {:ok,
              %{
                errors: [
                  %{message: "\"id\" must be a valid UUID", locations: [%{line: 1, column: 68}]}
                ]
              }} ==
               TestSchema.run_query(@mutation, %{
                 "id" => @uuid,
                 "obj" => %{"nested" => %{"id" => "2"}}
               })
    end

    test "rejects an invalid field of an input object in a list" do
      assert {:ok,
              %{
                errors: [
                  %{message: "\"id\" must be a valid UUID", locations: [%{line: 1, column: 68}]}
                ]
              }} ==
               TestSchema.run_query(@mutation, %{
                 "id" => @uuid,
                 "obj" => %{"items" => [%{"id" => "3"}]}
               })
    end

    test "rejects a variable inside an input object literal" do
      assert {:ok,
              %{
                errors: [
                  %{message: "\"id\" must be a valid UUID", locations: [%{line: 1, column: 91}]}
                ]
              }} ==
               TestSchema.run_query(
                 "mutation($id: String) { do_something(id: \"#{@uuid}\", id_obj: {id: $id}) }",
                 %{"id" => "asdf"}
               )
    end

    test "rejects a variable inside a list literal" do
      assert {:ok,
              %{
                errors: [
                  %{message: "\"id\" must be a valid UUID", locations: [%{line: 1, column: 99}]}
                ]
              }} ==
               TestSchema.run_query(
                 "mutation($item: InputObject!) { do_something(id: \"#{@uuid}\", id_obj: {items: [$item]}) }",
                 %{"item" => %{"id" => "asdf"}}
               )
    end

    test "rejects invalid query arguments" do
      assert {:ok,
              %{
                errors: [
                  %{message: "\"list\" must have at least 2 items"},
                  %{message: "\"number\" must be greater than or equal to 2"}
                ]
              }} =
               TestSchema.run_query(
                 "query($list: [Int!]!, $n: Int) { test(list: $list, number: $n, regexField: \"A1\") }",
                 %{"list" => [1], "n" => 1}
               )
    end
  end
end
