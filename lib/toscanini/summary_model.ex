defmodule Toscanini.SummaryModel do
  @moduledoc """
  Modelo pedido para o resumo de um episódio (`params.summary_model` do pipeline).

  Três formas:

    * `"premium"`: a cadeia do caso `podcast/episode-premium` do perfil ativo. É o que as
      assinaturas com `premium_summary` usam, para o modelo acompanhar a troca de perfil.
    * um apelido (`"sonnet"`, `"haiku"`, `"opus"`, `"deepseek"`, `"gpt"`).
    * um id completo (`"openrouter/anthropic/claude-sonnet-5.5"`).

  Nas duas últimas o modelo vale em qualquer perfil, e a cadeia normal do resumo
  (`podcast/episode`) fica de reserva. Sem `summary_model`, a vox-intelligence usa a
  cadeia normal. A verificação do resumo (`podcast/episode-verify`) não muda.
  """

  alias Toscanini.ModelRouting

  @premium "premium"
  @premium_case "podcast/episode-premium"
  @default_case "podcast/episode"

  @aliases %{
    "sonnet"   => "openrouter/anthropic/claude-sonnet-5.5",
    "haiku"    => "openrouter/anthropic/claude-haiku-5.5",
    "opus"     => "openrouter/anthropic/claude-opus-5.5",
    "deepseek" => "openrouter/deepseek/deepseek-v4-pro",
    "gpt"      => "openrouter/openai/gpt-5.2"
  }

  def premium, do: @premium

  @doc "Valores curtos aceitos, para mensagens de erro."
  def names, do: [@premium | @aliases |> Map.keys() |> Enum.sort()]

  @doc "`{:ok, valor normalizado}`, `{:ok, nil}` se não veio nada, ou `:error`."
  def parse(nil), do: {:ok, nil}

  def parse(value) when is_binary(value) do
    v = value |> String.trim() |> String.downcase()

    cond do
      v == "" -> {:ok, nil}
      v in names() -> {:ok, v}
      ModelRouting.validate_chain([v]) == :ok -> {:ok, v}
      true -> :error
    end
  end

  def parse(_), do: :error

  @doc """
  Normaliza `summary_model` num mapa de params: `{:ok, params}` (sem a chave, se vazia)
  ou `{:error, mensagem}`.
  """
  def put_param(params, value) do
    case parse(value) do
      {:ok, nil} -> {:ok, Map.delete(params, "summary_model")}
      {:ok, v} -> {:ok, Map.put(params, "summary_model", v)}
      :error -> {:error, "summary_model: use #{Enum.join(names(), ", ")} ou <provider>/<id>"}
    end
  end

  @doc "Opções `:model` e `:fallback_models` para `VoxIntelligence.process_podcast/4`."
  def opts(value) do
    case chain(value) do
      [model | rest] -> [model: model, fallback_models: rest]
      _ -> []
    end
  end

  defp chain(value) do
    case parse(value) do
      {:ok, nil} -> nil
      {:ok, @premium} -> ModelRouting.chain(@premium_case)
      {:ok, v} -> Enum.uniq([Map.get(@aliases, v, v) | ModelRouting.chain(@default_case) || []])
      :error -> nil
    end
  end
end
