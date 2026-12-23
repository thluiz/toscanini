defmodule Toscanini.Pipelines do
  @collectors %{
    "pocketcasts" => Toscanini.Collectors.Pocketcasts,
    "youtube"     => Toscanini.Collectors.Youtube
  }

  # `config :toscanini, :collectors` troca coletores nos testes (sem rede).
  def collector(name) do
    :toscanini |> Application.get_env(:collectors, %{}) |> Map.get(name, Map.get(@collectors, name))
  end
end
