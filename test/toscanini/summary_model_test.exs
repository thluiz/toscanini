defmodule Toscanini.SummaryModelTest do
  @moduledoc "Modelo pedido para o resumo. async: false — mexe em Application env + FS."
  use Toscanini.DataCase, async: false
  import Plug.Conn
  import Phoenix.ConnTest

  alias Toscanini.{ModelRouting, SummaryModel}

  @endpoint ToscaniniWeb.Endpoint
  @seed Path.expand("../../priv/model_routing.default.json", __DIR__)
  @sonnet "openrouter/anthropic/claude-sonnet-5.5"
  @haiku "openrouter/anthropic/claude-haiku-5.5"

  setup do
    tmp = Path.join(System.tmp_dir!(), "summary_model_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    prev = for k <- [:data_dir, :model_routing_seed, :model_routing_notify], into: %{}, do: {k, Application.get_env(:toscanini, k)}
    Application.put_env(:toscanini, :data_dir, tmp)
    Application.put_env(:toscanini, :model_routing_seed, @seed)
    Application.put_env(:toscanini, :model_routing_notify, false)

    on_exit(fn ->
      for {k, v} <- prev do
        if v, do: Application.put_env(:toscanini, k, v), else: Application.delete_env(:toscanini, k)
      end

      File.rm_rf!(tmp)
    end)

    :ok
  end

  test "sem modelo pedido, nada muda na chamada" do
    assert SummaryModel.opts(nil) == []
    assert SummaryModel.opts("") == []
  end

  test "premium segue o perfil ativo" do
    {:ok, _} = ModelRouting.set_profile("anthropic")
    assert SummaryModel.opts("premium")[:model] == @sonnet
    {:ok, _} = ModelRouting.set_profile("third-party")
    opts = SummaryModel.opts("premium")
    assert [opts[:model] | opts[:fallback_models]] == ModelRouting.chain("podcast/episode")
  end

  test "apelido e id completo valem em qualquer perfil, com a cadeia normal de reserva" do
    {:ok, _} = ModelRouting.set_profile("third-party")

    for v <- ["sonnet", " Sonnet ", @sonnet] do
      opts = SummaryModel.opts(v)
      assert opts[:model] == @sonnet
      assert opts[:fallback_models] == ModelRouting.chain("podcast/episode")
    end
  end

  test "modelo que já está na cadeia não se repete" do
    {:ok, _} = ModelRouting.set_profile("anthropic")
    opts = SummaryModel.opts("haiku")
    assert opts[:model] == @haiku
    refute @haiku in opts[:fallback_models]
  end

  test "put_param normaliza, limpa vazio e recusa desconhecido" do
    assert SummaryModel.put_param(%{"url" => "u"}, "SONNET") == {:ok, %{"url" => "u", "summary_model" => "sonnet"}}
    assert SummaryModel.put_param(%{"summary_model" => ""}, "") == {:ok, %{}}
    assert {:error, msg} = SummaryModel.put_param(%{}, "sonet")
    assert msg =~ "premium"
    assert {:error, _} = SummaryModel.put_param(%{}, 1)
  end

  test "POST /jobs e /batch recusam modelo desconhecido sem criar pipeline" do
    before = Repo.aggregate(Toscanini.Pipeline, :count)
    new = fn -> build_conn() |> put_req_header("accept", "application/json") end
    assert %{"error" => "invalid_summary_model"} =
             json_response(post(new.(), "/api/orchestrator/jobs", %{"url" => "https://x.test/a", "summary_model" => "sonet"}), 422)
    assert %{"error" => "invalid_summary_model"} =
             json_response(post(new.(), "/api/orchestrator/batch", %{"urls" => "https://x.test/a", "summary_model" => "sonet"}), 422)
    assert Repo.aggregate(Toscanini.Pipeline, :count) == before
  end
end
