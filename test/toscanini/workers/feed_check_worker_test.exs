defmodule Toscanini.Workers.FeedCheckWorkerTest do
  use ExUnit.Case, async: true

  alias Toscanini.Workers.FeedCheckWorker

  @err {:error, "youtube feed HTTP 503"}

  test "1ª e 2ª falha seguidas: sem aviso" do
    assert FeedCheckWorker.notification(0, @err) == :none
    assert FeedCheckWorker.notification(1, @err) == :none
  end

  test "3ª falha seguida: avisa uma vez" do
    assert FeedCheckWorker.notification(2, @err) == {:failing, 3, "youtube feed HTTP 503"}
  end

  test "da 4ª em diante: não repete o aviso" do
    assert FeedCheckWorker.notification(3, @err) == :none
    assert FeedCheckWorker.notification(10, @err) == :none
  end

  test "voltou depois de ter avisado: aviso de recuperação" do
    assert FeedCheckWorker.notification(3, {:ok, :no_change}) == {:recovered, 3}
    assert FeedCheckWorker.notification(8, {:ok, {:submitted, 2}}) == {:recovered, 8}
  end

  test "voltou antes de avisar, ou nunca falhou: sem aviso" do
    assert FeedCheckWorker.notification(0, {:ok, :no_change}) == :none
    assert FeedCheckWorker.notification(2, {:ok, :no_change}) == :none
  end
end
