defmodule OpenPlaatoKeg.Metrics do
  use Prometheus.Metric
  require Logger

  alias OpenPlaatoKeg.Models.AirlockData
  alias OpenPlaatoKeg.Models.DataLog

  @airlock_max_age_seconds 900

  def init(registry \\ :default) do
    Summary.declare(
      name: :telemetry_scrape_duration_seconds,
      help: "Scrape duration",
      labels: ["registry"],
      registry: registry
    )

    Summary.declare(
      name: :telemetry_scrape_size_bytes,
      help: "Scrape size, uncompressed",
      labels: ["registry"],
      registry: registry
    )

    Gauge.declare(
      name: :plaato_keg,
      help: "Plaato keg metrics",
      labels: ["id", "type"],
      registry: registry
    )

    Gauge.declare(
      name: :plaato_airlock_temperature,
      help: "Plaato airlock temperature",
      labels: ["id"],
      registry: registry
    )

    Gauge.declare(
      name: :plaato_airlock_bubbles_per_min,
      help: "Plaato airlock bubbles per minute",
      labels: ["id"],
      registry: registry
    )
  end

  def scrape_data(format \\ :prometheus_text_format, registry \\ :default) do
    scrape =
      Summary.observe_duration(
        [
          registry: registry,
          name: :telemetry_scrape_duration_seconds,
          labels: [registry]
        ],
        fn ->
          publish_airlocks(registry)
          format.format(registry)
        end
      )

    Summary.observe(
      [registry: registry, name: :telemetry_scrape_size_bytes, labels: [registry]],
      :erlang.iolist_size(scrape)
    )

    scrape
  end

  def publish(id, keg_data, registry \\ :default) do
    Enum.each(keg_data, fn {key, value} ->
      record_metric(id, key, value, registry)
    end)
  rescue
    error ->
      Logger.error("Failed to publish metrics",
        data: inspect([keg_data: keg_data, error: error], limit: :infinity)
      )
  end

  defp publish_airlocks(registry) do
    now = System.system_time(:second)

    AirlockData.devices()
    |> Enum.each(fn id ->
      if airlock_fresh?(id, now) do
        publish_airlock(AirlockData.get(id), registry)
      else
        remove_airlock_metrics(id, registry)
      end
    end)
  rescue
    error ->
      Logger.error("Failed to publish airlock metrics",
        data: inspect([error: error], limit: :infinity)
      )
  catch
    kind, reason ->
      Logger.error("Failed to publish airlock metrics",
        data: inspect([kind: kind, reason: reason], limit: :infinity)
      )
  end

  defp airlock_fresh?(id, now) do
    case DataLog.last_logged_at(:airlock, id) do
      nil -> false
      last_update -> now - last_update <= @airlock_max_age_seconds
    end
  end

  defp publish_airlock(%{id: id} = airlock, registry) do
    set_or_remove_gauge(:plaato_airlock_temperature, id, airlock[:temperature], registry)
    set_or_remove_gauge(:plaato_airlock_bubbles_per_min, id, airlock[:bubbles_per_min], registry)
  end

  defp remove_airlock_metrics(id, registry) do
    remove_gauge(:plaato_airlock_temperature, id, registry)
    remove_gauge(:plaato_airlock_bubbles_per_min, id, registry)
  end

  defp set_or_remove_gauge(name, id, value, registry) do
    case parse_number(value) do
      {:ok, number} ->
        Gauge.set([name: name, labels: [id], registry: registry], number)

      :error ->
        remove_gauge(name, id, registry)
    end
  end

  defp remove_gauge(name, id, registry) do
    Gauge.remove(name: name, labels: [id], registry: registry)
  end

  defp record_metric(id, key, value, registry) do
    set_gauge(:plaato_keg, [id, key], value, registry)
  end

  defp set_gauge(name, labels, value, registry) do
    case parse_number(value) do
      {:ok, number} ->
        Gauge.set([name: name, labels: labels, registry: registry], number)

      :error ->
        :skip
    end
  end

  defp parse_number(value) when is_binary(value) do
    case Float.parse(value) do
      {number, ""} -> {:ok, number}
      _ -> :error
    end
  end

  defp parse_number(_value), do: :error
end
