defmodule BrandoShopify.Sync.SlowPassRuleTest do
  @moduledoc "The cadence rule itself, which needs no database."

  use ExUnit.Case, async: true

  alias BrandoShopify.Sync.SlowPass

  @now ~U[2026-11-29 03:00:00Z]
  @day 86_400

  test "due when no pass has completed" do
    assert SlowPass.due?(nil, @day, @now)
  end

  test "due once the interval has passed since the last began, to the second" do
    refute SlowPass.due?(~U[2026-11-28 03:00:01Z], @day, @now)
    assert SlowPass.due?(~U[2026-11-28 03:00:00Z], @day, @now)
    assert SlowPass.due?(~U[2026-11-20 03:00:00Z], @day, @now)
  end

  test "a shorter interval comes due sooner" do
    refute SlowPass.due?(~U[2026-11-29 02:30:00Z], 3_600, @now)
    assert SlowPass.due?(~U[2026-11-29 02:00:00Z], 3_600, @now)
  end

  test ":never is never due, even with no pass on record" do
    refute SlowPass.due?(nil, :never, @now)
    refute SlowPass.due?(~U[2020-01-01 00:00:00Z], :never, @now)
  end

  test "every check is a function of the store's config" do
    assert [{:deleted, _} | _] = SlowPass.checks()
    for {name, check} <- SlowPass.checks(), do: assert(is_atom(name) and is_function(check, 1))
  end
end
