defmodule Toscanini.Repo.Migrations.CreateEpisodeSlugs do
  use Ecto.Migration

  # Dono de cada slug (Toscanini.EpisodeSlug). O slug dá nome ao MP3, ao JSON, ao
  # arquivo no Vox e à chave no S3: dois episódios não podem ter o mesmo.
  def change do
    create table(:episode_slugs, primary_key: false) do
      add :slug, :string, primary_key: true
      add :episode_key, :string, null: false
      add :pipeline_id, :string, null: false
      # Slug que o episódio teria e o dono dele, quando já estava ocupado.
      add :wanted_slug, :string
      add :conflict_with, :string
      timestamps()
    end

    create unique_index(:episode_slugs, [:episode_key])
  end
end
