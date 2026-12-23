defmodule Toscanini.FakeCollector do
  @moduledoc "Coletor sem rede: `:fake_episodes` (url => meta) e o registro dos downloads."

  def metadata(url) do
    case Application.get_env(:toscanini, :fake_episodes, %{})[url] do
      nil -> {:error, "sem metadados"}
      meta -> {:ok, meta}
    end
  end

  def collect(meta, url) do
    send(Application.get_env(:toscanini, :fake_collector_pid), {:download, meta.slug})
    {:ok, %{"slug" => meta.slug, "title" => meta.title, "source_url" => url}}
  end
end
