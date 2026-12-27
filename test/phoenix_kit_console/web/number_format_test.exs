defmodule PhoenixKitConsole.Web.NumberFormatTest do
  use ExUnit.Case, async: true

  alias PhoenixKitConsole.Web.{GenericReport, ItemCards}

  test "a float reads as the card's number does" do
    for {v, text} <- [
          {5.0, "5"},
          {1_234_567.0, "1 234 567"},
          {1_234.5, "1 234.50"},
          {-1_234.5, "-1 234.50"},
          {0.0, "0"},
          {0.5, "0.50"},
          {0.004, "0.0040"},
          {-0.00012, "-0.00012"}
        ],
        do: assert(ItemCards.format(v) == text)
  end

  test "bars of numbers below 1 use the whole height" do
    assert ItemCards.bars([["a", 0.1], ["b", 0.2]]) == [19, 38]
    assert ItemCards.bars([["a", 0], ["b", -1]]) == [0, 0]
  end

  test "columns with the same title keep their own values" do
    table = %{"kind" => "table", "data" => %{"columns" => ["N", "N"], "rows" => [[1, 2], [3]]}}

    assert %{tables: [{"", ["N", "N"], [[1, 2], [3, nil]]}]} =
             GenericReport.sections(%{"plain" => [table]})
  end
end
