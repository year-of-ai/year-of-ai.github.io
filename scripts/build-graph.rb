#!/usr/bin/env ruby
# frozen_string_literal: true

# build-graph.rb — write a member knowledge base's link graph as JSON.
#
# Why: the theme's graph view (obsidian full-graph + local-graph panel) only
# draws edges from [[wiki-links]], and member content uses ordinary Markdown
# links, so every member graph renders as unconnected dots. GitHub Pages runs
# Jekyll in safe mode (no custom plugins), so the graph is GENERATED here,
# deterministically and without a model, and committed beside the content:
# the grow tick runs this after Illustrate and before publish, and the hub's
# sync can merge every member's file into one org graph.
#
# What it reads (from a member checkout, the same files Jekyll publishes):
#   - every .md / .markdown file not matched by _config.yml `exclude:` or the
#     plumbing dirs below; front matter gives title, url (permalink), section
#     (categories/category), tags, date, preview, layout
#   - body links in every style members use:
#       [t](../history/edo-period.md)                    relative file link
#       [t]({{ '/news/people/x/' | relative_url }})      site-relative, Liquid
#       [t](/news/people/x/)                             bare root (flagged: it
#                                                        skips the baseurl)
#       [t](https://<org>.github.io/<member>/...)        another member
#       [t](https://github.com/<org>/<member>)           another member (repo)
#       [t](https://en.wikipedia.org/...)                external source
#   - optional front matter keys `related:` (slugs or urls in this member) and
#     `see_also:` ("<member>/<slug-or-url>" or a full url) for curated edges
#
# Output (graph/v1, stable key order, no timestamps, so an unchanged member
# produces a byte-identical file):
#   { schema, org, member, baseurl, stats, nodes[], edges[], members[], sources[], issues[] }
#   nodes:   { id, kind: article|section|page, title, url, section, tags, date, preview }
#   edges:   { source, target, type: links_to|in_section|related|see_also, weight }
#            cross-member targets are "member:<name>" or "member:<name>:<url>"
#   sources: { domain, count } external domains cited, most cited first
#   issues:  { type: broken|missing_baseurl|orphan, source, target? }
#
# Usage:
#   ruby scripts/build-graph.rb [--root DIR] [--out FILE] [--member NAME]
#                               [--org ORG] [--baseurl /x] [--roster a,b,c]
#                               [--check] [--quiet]
#     --root     member checkout (default .)
#     --out      where to write (default <root>/assets/data/graph.json; "-" = stdout)
#     --member, --org, --baseurl  default from <root>/_config.yml
#                (repository_name, github_user, baseurl)
#     --roster   the org's member names (the hub passes them from
#                _data/lineage.yml); without it a <org>.github.io/<x>/ link is
#                counted as a source, since x may be a hub page, not a member
#     --check    write nothing; exit 1 if any broken internal link is found
#     --quiet    no summary on stderr
#
# Exit: 0 ok, 1 --check found broken links, 2 bad usage / unreadable root.

require "date"
require "fileutils"
require "json"
require "optparse"
require "pathname"
require "set"
require "uri"
require "yaml"

module BuildGraph
  SCHEMA = "graph/v1"
  PLUMBING = %r{(\A|/)(\.git|\.github|\.claude|_site|telemetry|node_modules|vendor|\.jekyll-cache)(/|\z)}
  MD_EXT = /\.(md|markdown)\z/i
  # Markdown inline link, not an image: [text](target "title")
  LINK = /(?<!!)\[(?:[^\[\]]|\[[^\[\]]*\])*\]\(\s*(\{\{.*?\}\}|<[^>]*>|[^)\s]+)(?:\s+"[^"]*")?\s*\)/
  LIQUID_URL = /\A\{\{\s*["']([^"']+)["']\s*\|\s*(?:relative_url|absolute_url)\s*\}\}\z/
  FENCE = /^(```|~~~).*?^\1[^\n]*$/m

  module_function

  def front_matter(text)
    return [{}, text] unless text.start_with?("---")

    m = text.match(/\A---\s*\n(.*?)\n---\s*(?:\n|\z)/m)
    return [{}, text] unless m

    data = begin
      YAML.safe_load(m[1], permitted_classes: [Date, Time], aliases: true) || {}
    rescue Psych::Exception
      {} # malformed front matter: treat as none; the date normalizer owns that repair
    end
    [data.is_a?(Hash) ? data : {}, m.post_match]
  end

  def load_config(root)
    path = File.join(root, "_config.yml")
    return {} unless File.file?(path)

    YAML.safe_load(File.read(path), permitted_classes: [Date, Time], aliases: true) || {}
  rescue Psych::Exception
    {}
  end

  def excluded?(rel, patterns)
    patterns.any? do |pat|
      pat = pat.to_s
      if pat.end_with?("/")
        rel.start_with?(pat)
      else
        rel == pat || File.fnmatch?(pat, rel, File::FNM_PATHNAME) || rel.start_with?("#{pat}/")
      end
    end
  end

  # Normalize a site-relative url for lookup: one leading slash, no query or
  # anchor, "index"/".html"/".md" dropped, trailing slash on directory-style urls.
  def norm(url)
    u = url.to_s.sub(/[?#].*\z/, "")
    u = "/#{u}" unless u.start_with?("/")
    u = u.gsub(%r{/+}, "/")
    u = u.sub(%r{/index(\.html|\.md|\.markdown)?\z}i, "/")
    u = u.sub(/\.(html|md|markdown)\z/i, "/")
    u = "#{u}/" unless u.end_with?("/") || File.basename(u).include?(".")
    u
  end

  def slugify(str)
    str.to_s.downcase.gsub(/&/, " and ").gsub(/[^a-z0-9]+/, "-").gsub(/\A-|-\z/, "")
  end

  def section_of(fm)
    cats = fm["categories"]
    cats = cats.split(/[\s,]+/) if cats.is_a?(String)
    (Array(cats).first || fm["category"])&.to_s
  end

  def page_url(rel, fm, has_index)
    if fm["permalink"].is_a?(String) && !fm["permalink"].include?(":")
      return norm(fm["permalink"])
    end

    base = File.basename(rel)
    if rel =~ %r{(\A|/)_posts/} && base =~ /\A(\d{4})-(\d{2})-(\d{2})-(.+)#{MD_EXT}/
      # Jekyll's pretty default for posts; members set explicit permalinks, so
      # this fallback is only a best effort.
      slug = Regexp.last_match(4)
      cat = section_of(fm)
      prefix = cat ? "/#{slugify(cat)}" : ""
      return norm("#{prefix}/#{Regexp.last_match(1)}/#{Regexp.last_match(2)}/#{Regexp.last_match(3)}/#{slug}/")
    end
    return "/" if base =~ /\AREADME#{MD_EXT}/i && File.dirname(rel) == "." && !has_index

    norm(rel.sub(MD_EXT, ""))
  end

  def strip_code(body)
    body.gsub(FENCE, "").gsub(/`[^`\n]*`/, "")
  end

  class Builder
    attr_reader :nodes, :edges, :issues, :sources, :members

    def initialize(root:, member:, org:, baseurl:, roster: nil)
      @roster = roster && Set.new(roster.map(&:to_s))
      @root = File.expand_path(root)
      @member = member.to_s
      @org = org.to_s
      @baseurl = baseurl.to_s.sub(%r{/\z}, "")
      @nodes = {}   # url => node
      @by_path = {} # rel path => url
      @docs = []    # [rel, fm, body, url]
      @edges = Hash.new(0)
      @issues = []
      @sources = Hash.new(0)
      @members = Set.new
    end

    def run
      collect
      add_sections
      @docs.each { |rel, fm, body, url| scan(rel, fm, body, url) }
      find_orphans
      self
    end

    def to_h
      edge_list = @edges.map { |(s, t, ty), w| { "source" => s, "target" => t, "type" => ty, "weight" => w } }
                        .sort_by { |e| [e["type"], e["source"], e["target"]] }
      node_list = @nodes.values.sort_by { |n| [n["kind"], n["id"]] }
      issues = @issues.uniq.sort_by { |i| [i["type"], i["source"], i["target"].to_s] }
      {
        "schema" => SCHEMA,
        "org" => @org,
        "member" => @member,
        "baseurl" => @baseurl,
        "stats" => stats(node_list, edge_list, issues),
        "nodes" => node_list,
        "edges" => edge_list,
        "members" => @members.to_a.sort,
        "sources" => @sources.sort_by { |d, c| [-c, d] }.map { |d, c| { "domain" => d, "count" => c } },
        "issues" => issues
      }
    end

    private

    def stats(nodes, edges, issues)
      by_kind = ->(list, key) { list.group_by { |x| x[key] }.transform_values(&:size).sort.to_h }
      {
        "nodes" => nodes.size,
        "edges" => edges.size,
        "nodes_by_kind" => by_kind.call(nodes, "kind"),
        "edges_by_type" => by_kind.call(edges, "type"),
        "issues_by_type" => by_kind.call(issues, "type")
      }
    end

    def collect
      cfg = BuildGraph.load_config(@root)
      excludes = Array(cfg["exclude"])
      files = Dir.glob("**/*", File::FNM_DOTMATCH, base: @root).sort.select do |rel|
        rel =~ MD_EXT && File.file?(File.join(@root, rel)) && rel !~ PLUMBING && !BuildGraph.excluded?(rel, excludes)
      end
      has_index = Dir.glob("index.{html,md,markdown}", base: @root).any?
      files.each do |rel|
        fm, body = BuildGraph.front_matter(File.read(File.join(@root, rel), encoding: "UTF-8").scrub)
        next if fm["published"] == false

        url = BuildGraph.page_url(rel, fm, has_index)
        @by_path[rel] = url
        @docs << [rel, fm, body, url]
        @nodes[url] = node_for(rel, fm, body, url)
      end
    end

    def node_for(rel, fm, body, url)
      title = fm["title"] || body[/^#\s+(.+)$/, 1] || File.basename(rel).sub(MD_EXT, "")
      kind = if fm["layout"].to_s == "section" || File.basename(rel) =~ /\Aindex#{MD_EXT}/i && fm["category"]
               "section"
             elsif section_of_doc(fm)
               "article"
             else
               "page"
             end
      {
        "id" => url,
        "kind" => kind,
        "title" => title.to_s.strip,
        "url" => url,
        "section" => section_of_doc(fm),
        "tags" => Array(fm["tags"]).map(&:to_s).sort,
        "date" => fm["date"]&.to_s&.slice(0, 10),
        "preview" => fm["preview"]&.to_s
      }.compact
    end

    def section_of_doc(fm)
      BuildGraph.section_of(fm)
    end

    # One section node per section name: the member's own section page when it
    # has one, else a synthetic "section:<slug>" node. Every article gets an
    # in_section edge.
    def add_sections
      pages = {}
      @nodes.each_value { |n| pages[n["section"]] ||= n["id"] if n["kind"] == "section" && n["section"] }
      @nodes.values.select { |n| n["kind"] == "article" }.each do |n|
        sec = n["section"]
        target = pages[sec]
        unless target
          target = "section:#{BuildGraph.slugify(sec)}"
          @nodes[target] ||= { "id" => target, "kind" => "section", "title" => sec, "section" => sec, "tags" => [] }
          pages[sec] = target
        end
        @edges[[n["id"], target, "in_section"]] += 1 unless target == n["id"]
      end
    end

    def scan(rel, fm, body, url)
      BuildGraph.strip_code(body).scan(LINK) do |(raw)|
        link(rel, url, raw.delete_prefix("<").delete_suffix(">"))
      end
      Array(fm["related"]).each { |r| curated(rel, url, r.to_s, "related") }
      Array(fm["see_also"]).each { |r| curated(rel, url, r.to_s, "see_also") }
    end

    def link(rel, from, raw)
      return if raw.empty? || raw.start_with?("#", "mailto:", "tel:", "javascript:")

      if (m = raw.match(LIQUID_URL))
        return internal(from, BuildGraph.norm(m[1]), raw)
      end
      return if raw.include?("{{") || raw.include?("{%") # other Liquid: not resolvable statically

      if raw =~ %r{\Ahttps?://}i
        external(from, raw)
      elsif raw.start_with?("/")
        path = raw
        if !@baseurl.empty? && (path == @baseurl || path.start_with?("#{@baseurl}/"))
          path = path.delete_prefix(@baseurl)
        else
          @issues << { "type" => "missing_baseurl", "source" => from, "target" => raw } unless @baseurl.empty?
        end
        internal(from, BuildGraph.norm(path), raw)
      else
        relative(rel, from, raw)
      end
    end

    def relative(rel, from, raw)
      target = raw.sub(/[?#].*\z/, "")
      return if target.empty?

      joined = Pathname.new(File.dirname(rel)).join(URI::DEFAULT_PARSER.unescape(target)).cleanpath.to_s
      if target =~ MD_EXT
        url = @by_path[joined]
        return add_edge(from, url, "links_to") if url

        return @issues << { "type" => "broken", "source" => from, "target" => raw }
      end
      # a directory or extensionless relative link: resolve against the page url
      internal(from, BuildGraph.norm(Pathname.new(from).join(target).cleanpath.to_s), raw)
    end

    def internal(from, url, raw)
      found = lookup(url)
      return add_edge(from, found, "links_to") if found

      # asset links (images, json, pdf) are not pages; only page-like urls count as broken
      return if File.extname(url.chomp("/")).match?(/\.(png|jpe?g|gif|svg|webp|json|xml|pdf|csv|txt|ico)\z/i)

      @issues << { "type" => "broken", "source" => from, "target" => raw }
    end

    def lookup(url)
      return url if @nodes.key?(url)

      alt = url.end_with?("/") ? url.chomp("/") : "#{url}/"
      @nodes.key?(alt) ? alt : nil
    end

    def external(from, raw)
      uri = URI.parse(raw)
      host = uri.host.to_s.downcase
      parts = uri.path.to_s.split("/").reject(&:empty?)
      if !@org.empty? && host == "#{@org.downcase}.github.io" && parts.any? && member?(parts.first)
        cross(from, parts.first, "/#{parts.drop(1).join('/')}")
      elsif !@org.empty? && host == "github.com" && parts[0].to_s.casecmp?(@org) && parts[1]
        cross(from, parts[1], nil)
      else
        @sources[host.sub(/\Awww\./, "")] += 1 unless host.empty?
      end
    rescue URI::InvalidURIError
      nil # not a url we can classify; leave it out of the graph
    end

    # <org>.github.io/<x>/ is a member site only when x is on the roster (or is
    # this member); without a roster it may be a page of the org's hub site, so
    # it is counted as a source instead of guessed at.
    def member?(name)
      name == @member || (@roster ? @roster.include?(name) : false)
    end

    # A link to another repo of the same org. The org's own hub site and the
    # member itself are not cross-member edges.
    def cross(from, name, path)
      return if name.end_with?(".github.io")
      if name == @member
        found = path && lookup(BuildGraph.norm(path))
        add_edge(from, found, "links_to") if found
        return
      end

      @members << name
      target = path && path != "/" ? "member:#{name}:#{BuildGraph.norm(path)}" : "member:#{name}"
      add_edge(from, target, "see_also")
    end

    def curated(rel, from, ref, type)
      if ref =~ %r{\Ahttps?://}i
        return external(from, ref) unless type == "related"
      end
      if type == "see_also" && ref.include?("/") && !ref.start_with?("/", ".")
        name, rest = ref.split("/", 2)
        return cross(from, name, rest.to_s.empty? ? nil : "/#{rest}") if name != @member

        ref = "/#{rest}"
      end
      found = lookup(BuildGraph.norm(ref)) || slug_lookup(ref) || (ref =~ MD_EXT && @by_path[Pathname.new(File.dirname(rel)).join(ref).cleanpath.to_s])
      return add_edge(from, found, type) if found

      @issues << { "type" => "broken", "source" => from, "target" => "#{type}: #{ref}" }
    end

    def slug_lookup(ref)
      slug = File.basename(ref.chomp("/")).sub(MD_EXT, "").sub(/\A\d{4}-\d{2}-\d{2}-/, "")
      hits = @nodes.keys.select { |u| File.basename(u.chomp("/")) == slug }
      hits.size == 1 ? hits.first : nil
    end

    def add_edge(from, to, type)
      return true if from == to

      @edges[[from, to, type]] += 1
      true
    end

    def find_orphans
      inbound = Set.new
      @edges.each_key { |(_s, t, ty)| inbound << t unless ty == "in_section" }
      @nodes.each_value do |n|
        next unless n["kind"] == "article"

        @issues << { "type" => "orphan", "source" => n["id"] } unless inbound.include?(n["id"])
      end
    end
  end

  def main(argv)
    opts = { root: ".", out: nil, member: nil, org: nil, baseurl: nil, roster: nil, check: false, quiet: false }
    OptionParser.new do |o|
      o.banner = "usage: build-graph.rb [--root DIR] [--out FILE|-] [--member NAME] [--org ORG] [--baseurl /x] [--roster a,b] [--check] [--quiet]"
      o.on("--root DIR") { |v| opts[:root] = v }
      o.on("--out FILE") { |v| opts[:out] = v }
      o.on("--member NAME") { |v| opts[:member] = v }
      o.on("--org ORG") { |v| opts[:org] = v }
      o.on("--baseurl PATH") { |v| opts[:baseurl] = v }
      o.on("--roster NAMES") { |v| opts[:roster] = v.split(/[\s,]+/).reject(&:empty?) }
      o.on("--check") { opts[:check] = true }
      o.on("--quiet") { opts[:quiet] = true }
    end.parse!(argv)

    root = opts[:root]
    unless File.directory?(root)
      warn "build-graph: no such directory: #{root}"
      return 2
    end

    cfg = load_config(root)
    member = opts[:member] || cfg["repository_name"] || File.basename(File.expand_path(root))
    org = opts[:org] || cfg["github_user"] || cfg["repository"].to_s.split("/").first.to_s
    baseurl = opts[:baseurl] || cfg["baseurl"].to_s
    graph = Builder.new(root: root, member: member, org: org, baseurl: baseurl, roster: opts[:roster]).run.to_h

    unless opts[:quiet]
      s = graph["stats"]
      warn "build-graph: #{org}/#{member} — #{s['nodes']} nodes, #{s['edges']} edges " \
           "#{s['edges_by_type'].to_json}, issues #{s['issues_by_type'].to_json}"
    end

    broken = graph["issues"].count { |i| i["type"] == "broken" }
    return(broken.positive? ? 1 : 0) if opts[:check]

    json = "#{JSON.pretty_generate(graph)}\n"
    out = opts[:out] || File.join(root, "assets", "data", "graph.json")
    if out == "-"
      $stdout.write(json)
    else
      FileUtils.mkdir_p(File.dirname(out))
      File.write(out, json) unless File.file?(out) && File.read(out) == json
    end
    0
  end
end

if $PROGRAM_NAME == __FILE__
  exit BuildGraph.main(ARGV)
end
