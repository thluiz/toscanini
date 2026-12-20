defmodule Toscanini.Workers.FeedSweepWorker do
  @moduledoc """
  Disparado de hora em hora pelo `Oban.Plugins.Cron`. Varre as assinaturas
  ativas, filtra as que estão "devidas" (`Feeds.due?/2`) e enfileira um
  `FeedCheckWorker` por assinatura — isolando falha/retry por feed.

  Os checks não saem todos no minuto 0: cada origem (`source`, ou seja, cada
  site de terceiro) tem os seus espalhados por `@window_s`, com no máximo
  `@max_gap_s` entre dois seguidos (ver `stagger/1`). Na hora-âncora da rede de
  segurança dezenas de feeds ficam devidos juntos, e a rajada de requisições ao
  mesmo host foi o que precedeu o "Sign in to confirm you're not a bot" do
  YouTube em 2026-12-15. A janela fica bem abaixo do `hot_grace_min` (10 min),
  então o check que sai minutos depois da hora cheia ainda conta como devido no
  sweep seguinte.
  """
  use Oban.Worker, queue: :feeds, max_attempts: 1

  require Logger
  alias Toscanini.Feeds
  alias Toscanini.Workers.FeedCheckWorker

  @window_s 300
  @max_gap_s 30

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    now = DateTime.utc_now()

    due =
      Feeds.list_active()
      |> Enum.filter(&Feeds.due?(&1, now))

    due
    |> stagger()
    |> Enum.each(fn {sub, delay} ->
      %{"subscription_id" => sub.id}
      |> FeedCheckWorker.new(schedule_in: delay)
      |> Oban.insert!()
    end)

    Logger.info("[FeedSweep] #{length(due)} assinatura(s) devida(s) enfileirada(s), espalhadas em até #{@window_s}s por origem")
    :ok
  end

  @doc """
  Atribui a cada assinatura um atraso em segundos. Agrupa por `source` e, dentro
  de cada grupo (ordenado por `id`, para o mesmo feed cair no mesmo lugar de uma
  hora para outra), o i-ésimo sai em `min(i * @max_gap_s, i * @window_s / n)`
  segundos: espalhados por igual na janela, ou a cada `@max_gap_s` quando são
  poucos. O primeiro de cada grupo sai na hora (atraso 0). Devolve `[{sub, delay}]`.
  """
  def stagger(subs) do
    subs
    |> Enum.group_by(& &1.source)
    |> Enum.flat_map(fn {_source, group} ->
      n = length(group)

      group
      |> Enum.sort_by(& &1.id)
      |> Enum.with_index()
      |> Enum.map(fn {sub, i} -> {sub, min(i * @max_gap_s, div(i * @window_s, n))} end)
    end)
  end
end
