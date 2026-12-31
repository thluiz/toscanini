defmodule Toscanini.FeedSubscription do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :string, autogenerate: false}
  @derive {Jason.Encoder, except: [:__meta__]}

  schema "feed_subscriptions" do
    field :source,            :string, default: "pocketcasts"
    field :feed_ref,          :string
    field :title,             :string
    field :active,            :boolean, default: true
    # Quando true, o pipeline roda a etapa de anotação automática (suggest→annotate)
    # antes de publicar. Só os programas marcados anotam — ver [[AnnotateWorker]].
    field :auto_annotate,     :boolean, default: false
    # Quando true, os episódios novos entram com `summary_model: "premium"` nos params: o
    # resumo usa a cadeia do caso `podcast/episode-premium` — ver [[SummaryModel]].
    field :premium_summary,   :boolean, default: false
    # Só source "youtube": quando true, o feed lê também a playlist de lives (UULV) além
    # dos vídeos longos, e a gravação entra depois que a live acaba. Default false = o
    # comportamento anterior (assinaturas antigas não mudam); `Feeds.subscribe/2` cria as
    # novas de YouTube com true.
    field :include_lives,     :boolean, default: false
    # JSON array serializado, ex.: ["thu","fri"]. nil/"[]" → sem janela quente (só a
    # rede de segurança, FeedsConfig.safety_hours_utc/0).
    field :check_days,        :string
    field :hot_interval_min,  :integer, default: 60
    field :idle_interval_min, :integer, default: 1440
    field :last_published_at, :utc_datetime
    field :last_episode_uuid, :string
    field :last_checked_at,   :utc_datetime
    field :etag,              :string
    field :last_modified,     :string
    # Checks seguidos que falharam; zera no primeiro que dá certo. Gravado só por
    # `Feeds.check/2` (fora da allowlist da API). Ver `FeedCheckWorker`.
    field :consecutive_failures, :integer, default: 0
    timestamps()
  end

  @castable ~w(source feed_ref title active auto_annotate premium_summary include_lives check_days hot_interval_min
               idle_interval_min last_published_at last_episode_uuid
               last_checked_at etag last_modified consecutive_failures)a

  def changeset(sub, attrs) do
    sub
    |> cast(attrs, @castable)
    |> validate_required([:source, :feed_ref])
    |> validate_inclusion(:source, ["pocketcasts", "rss", "youtube"])
    |> unique_constraint([:source, :feed_ref], name: :feed_subscriptions_source_feed_ref_index)
  end

  @doc "Lista de dias (strings lowercase, ex.: \"thu\") ou [] se não configurado."
  def check_days(%__MODULE__{check_days: nil}), do: []
  def check_days(%__MODULE__{check_days: ""}), do: []

  def check_days(%__MODULE__{check_days: raw}) do
    case Jason.decode(raw) do
      {:ok, list} when is_list(list) -> Enum.map(list, &String.downcase(to_string(&1)))
      _ -> []
    end
  end
end
