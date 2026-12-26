# frozen_string_literal: true

# Optional scheduled lookup. Keep the API key and the raw response out of
# Jekyll, the published site, workflow outputs and diagnostic messages.
require "json"
require "net/http"
require "time"
require "yaml"

module ScholarProfile
  module_function

  def papers(body, user)
    result = JSON.parse(body)
    return {} unless result.is_a?(Hash) && !result.key?("error") && result["articles"].is_a?(Array)

    checked_at = Time.now.utc.iso8601
    result["articles"].each_with_object({}) do |article, records|
      next unless article.is_a?(Hash) && article["cited_by"].is_a?(Hash)

      key = article["citation_id"]
      count = article["cited_by"]["value"]
      next unless key.is_a?(String) && key.match?(/\A#{Regexp.escape(user)}:[\w-]+\z/)
      next unless count.is_a?(Integer) && count >= 0

      records[key] = { "citations" => count, "updated_at" => checked_at }
    end
  end

  def fetch(user, api_key)
    uri = URI("https://serpapi.com/search.json")
    uri.query = URI.encode_www_form(engine: "google_scholar_author", author_id: user,
                                    hl: "en", num: 100, api_key: api_key)
    client = Net::HTTP.new(uri.host, uri.port)
    client.use_ssl = true
    client.open_timeout = 8
    client.read_timeout = 20
    client.max_retries = 0
    response = client.get(uri.request_uri)
    unless response.is_a?(Net::HTTPSuccess)
      warn "Scholar API HTTP #{response.code}. Using the public profile or last published counts."
      return {}
    end

    papers(response.body, user)
  rescue StandardError => e
    # URLs and response bodies can contain credentials.
    warn "Scholar API unavailable (#{e.class}). Using the public profile or last published counts."
    {}
  end
end

if $PROGRAM_NAME == __FILE__
  api_key = ENV.fetch("SERPAPI_KEY", "").strip
  if api_key.empty?
    puts "SerpApi is not configured. Using the public profile or last published counts."
    exit
  end

  user = YAML.safe_load_file("_data/socials.yml").fetch("scholar_userid")
  records = ScholarProfile.fetch(user, api_key)
  puts "Scholar API returned #{records.length} per-paper counts"
  unless records.empty?
    File.open(ENV.fetch("GITHUB_OUTPUT"), "a") { |f| f.puts "snapshot=#{JSON.generate("papers" => records)}" }
  end
end
