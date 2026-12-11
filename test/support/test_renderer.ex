defmodule PhoenixKitConsole.Test.Renderer do
  @moduledoc "A report renderer for tests: draws the answer's `views` and `period`."
  use Phoenix.Component

  def decode(%{"v" => 1, "boom" => true}), do: raise("bad answer")
  def decode(%{"v" => 1} = answer), do: {:ok, %{views: answer["views"], period: answer["period"]}}
  def decode(_answer), do: {:error, :version}

  def report(assigns) do
    ~H"""
    <form id="test-report-form" phx-change="filter">
      <select name="period"><option value="7d">7d</option><option value="30d">30d</option></select>
    </form>
    <p id="test-report">views={@report.views} period={@report.period} loading={to_string(@loading)}</p>
    """
  end
end
