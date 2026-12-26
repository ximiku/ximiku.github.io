# frozen_string_literal: true

require "cgi"
require "json"
require "nokogiri"
require "open-uri"
require "openssl"
require "socket"
require "time"
require "timeout"

module Jekyll
  module ScholarCitations
    SNAPSHOT = "scholar-citations.json"
    module_function

    # The author total, a neighbouring publication and an error page are not
    # evidence for this paper. Only accept an explicit number in its own row.
    def parse_profile(html, user)
      Nokogiri::HTML(html).css("tr.gsc_a_tr").each_with_object({}) do |row, counts|
        href = row.at_css("a.gsc_a_at")&.[]("href").to_s
        key = CGI.parse(href.partition("?").last)["citation_for_view"].first
        next unless key&.match?(/\A#{Regexp.escape(user)}:[\w-]+\z/)

        text = row.at_css(".gsc_a_ac")&.text.to_s.strip
        next unless text.match?(/\A(?:\d+|\d{1,3}(?:,\d{3})+)\z/)

        counts[key] = text.delete(",").to_i
      end
    end

    # The hosted build receives counts from the read-only Scholar job.
    # An empty result means use the snapshot, not a second network request.
    def profile_counts(user, json = ENV["SCHOLAR_PROFILE_JSON"])
      return fetch_profile(user) if json.nil?

      counts = JSON.parse(json)
      return {} unless counts.is_a?(Hash)

      counts.select { |key, n| key.start_with?("#{user}:") && n.is_a?(Integer) && n >= 0 }
    rescue JSON::ParserError
      {}
    end

    def fetch_profile(user, client: URI)
      url = "https://scholar.google.com/citations?user=#{CGI.escape(user)}&hl=en"
      html = client.open(url, "User-Agent" => "Jekyll citation badge (+https://github.com/ximiku/ximiku.github.io)",
                        open_timeout: 8, read_timeout: 10, redirect: false, &:read)
      parse_profile(html, user)
    rescue OpenURI::HTTPError, SocketError, SystemCallError, IOError, Timeout::Error, OpenSSL::SSL::SSLError => e
      Jekyll.logger.warn("Google Scholar:", "Profile unavailable (#{e.class}: #{e.message})")
      {}
    end

    def restore(site)
      path = site.in_source_dir(".last-published", SNAPSHOT)
      path = site.in_dest_dir(SNAPSHOT) unless File.file?(path)
      return {} unless File.file?(path)

      snapshot = JSON.parse(File.read(path))
      return {} unless snapshot.is_a?(Hash)

      saved = snapshot["papers"]
      return {} unless saved.is_a?(Hash)

      saved.select do |_, entry|
        entry.is_a?(Hash) && entry["citations"].is_a?(Integer) && entry["citations"] >= 0 &&
          entry["updated_at"].to_s.match?(/\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ\z/)
      end.transform_values { |entry| entry.slice("citations", "updated_at") }
    rescue JSON::ParserError => e
      Jekyll.logger.warn("Google Scholar:", "Invalid snapshot (#{e.class})")
      {}
    end

    def lookup(site, user, paper)
      # Jekyll resets site.data on every build, including in watch mode.
      data = site.data["citations"] ||= {}
      selected = data["selected"] ||= {}
      key = "#{user}:#{paper}"
      return selected[key]["citations"] if selected.key?(key)

      profiles = data["profiles"] ||= {}
      counts = profiles[user] ||= profile_counts(user)
      if counts.key?(key)
        record = { "citations" => counts[key], "updated_at" => Time.now.utc.iso8601 }
        Jekyll.logger.info("Google Scholar:", "Live #{key} = #{counts[key]}")
      else
        previous = data["previous"] ||= restore(site)
        record = [previous[key], data.dig("papers", key)].compact.max_by { |r| r.fetch("updated_at") }
        unless record
          Jekyll.logger.warn("Google Scholar:", "No verified count for #{key}")
          return nil
        end
        Jekyll.logger.warn("Google Scholar:", "Cached #{key} = #{record['citations']} as of #{record['updated_at']}")
      end
      selected[key] = record
      record["citations"]
    end
  end

  class GoogleScholarCitationsTag < Liquid::Tag
    def initialize(tag_name, params, tokens)
      super
      @user, @paper = params.split
    end

    def render(context)
      user = context[@user].to_s.strip
      paper = context[@paper].to_s.strip
      return "unavailable" if user.empty? || paper.empty?

      count = ScholarCitations.lookup(context.registers.fetch(:site), user, paper)
      count.nil? ? "unavailable" : count.to_s
    end
  end

  Hooks.register :site, :post_write do |site|
    papers = site.data.dig("citations", "selected")
    next if papers.nil? || papers.empty?

    File.write(site.in_dest_dir(ScholarCitations::SNAPSHOT), JSON.pretty_generate("papers" => papers) + "\n")
  end
end

Liquid::Template.register_tag("google_scholar_citations", Jekyll::GoogleScholarCitationsTag)
