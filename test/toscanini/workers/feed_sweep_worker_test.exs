defmodule Toscanini.Workers.FeedSweepWorkerTest do
  use ExUnit.Case, async: true

  alias Toscanini.Workers.FeedSweepWorker

  defp subs(source, n), do: for(i <- 1..n, do: %{id: "#{source}-#{String.pad_leading("#{i}", 3, "0")}", source: source})

  defp delays(result, source) do
    result
    |> Enum.filter(fn {s, _} -> s.source == source end)
    |> Enum.sort_by(fn {s, _} -> s.id end)
    |> Enum.map(fn {_, d} -> d end)
  end

  test "lista vazia" do
    assert FeedSweepWorker.stagger([]) == []
  end

  test "cada origem tem a própria janela, começando em 0" do
    result = FeedSweepWorker.stagger(subs("pocketcasts", 64) ++ subs("youtube", 16))

    assert length(result) == 80
    pc = delays(result, "pocketcasts")
    yt = delays(result, "youtube")

    # i * 300 / n: pocketcasts ~4,7s entre checks, youtube ~18,75s
    assert hd(pc) == 0 and Enum.at(pc, 1) == 4 and List.last(pc) == 295
    assert hd(yt) == 0 and Enum.at(yt, 1) == 18 and List.last(yt) == 281
  end

  test "poucos feeds: espaço máximo de 30s" do
    assert delays(FeedSweepWorker.stagger(subs("youtube", 3)), "youtube") == [0, 30, 60]
  end

  test "janela nunca passa de 300s, nem com muitos feeds, e não colapsa em 0" do
    ds = delays(FeedSweepWorker.stagger(subs("pocketcasts", 500)), "pocketcasts")
    assert Enum.all?(ds, &(&1 < 300))
    assert List.last(ds) == 299
    assert ds == Enum.sort(ds)
  end

  test "ordem estável por id, independente da ordem de entrada" do
    input = subs("youtube", 5)
    a = FeedSweepWorker.stagger(input) |> Enum.sort_by(fn {s, _} -> s.id end)
    b = FeedSweepWorker.stagger(Enum.reverse(input)) |> Enum.sort_by(fn {s, _} -> s.id end)
    assert a == b
  end
end
