#!/usr/bin/env ruby
# frozen_string_literal: true

#
# review-desk.rb — Track PRs awaiting your review and run /review-pr sessions in a cmux "Reviews" workspace
#
# Usage:
#   review-desk.sh watch [--interval 300] [--max-concurrent 3] [--team SLUG]...
#   review-desk.sh tick [--dry-run] [--team SLUG]...
#   review-desk.sh start [--again] <owner/repo#n | repo#n | n | PR URL> | --all
#   review-desk.sh dismiss|undismiss <owner/repo#n | repo#n | n | PR URL>
#   review-desk.sh adopt <owner/repo#n | PR URL>   (from inside a cmux tab running /review-pr)
#   review-desk.sh prepare <owner/repo#n>
#   review-desk.sh prune [--yes]
#   review-desk.sh bots on|off|status
#   review-desk.sh max-age <days>|off|status
#
# Requires: gh (GitHub CLI) authenticated, wt (worktrunk), cmux (optional); review-desk.sh installs watch's gems

require "json"
require "open3"
require "time"
require "optparse"
require "fileutils"
require "securerandom"
require "uri"
require "erb"
require "rbconfig"

module ReviewDesk
  STATE_DIR = File.expand_path("~/.local/state/review-desk")
  STATE_PATH = File.join(STATE_DIR, "state.json")
  LOCK_PATH = File.join(STATE_DIR, "state.lock")
  QUEUE_PATH = File.join(STATE_DIR, "queue.md")
  CONFIG_PATH = File.join(STATE_DIR, "config.json")
  VERDICT_DIR = File.join(STATE_DIR, "verdicts")
  REPO_LOCK_DIR = File.join(STATE_DIR, "locks")
  TIMING_LOG = File.join(STATE_DIR, "timing.log")
  PREPARE_ERROR = "worktree creation failed; see its tab"
  TAB_CLOSED_ERROR = "review tab closed before a verdict"
  MIGRATION_TEAM = "db-migration-reviewers"
  CHECKOUT_ROOT = File.expand_path("~/dev")
  SCRIPT_PATH = File.expand_path("~/.claude/skills/review-desk/scripts/review-desk.rb")
  WRAPPER_PATH = File.join(File.dirname(SCRIPT_PATH), "review-desk.sh")
  RETENTION_SECONDS = 24 * 3600
  FOLLOWUP_WINDOW_SECONDS = 14 * 86_400
  FULL_REF = %r{\A[\w.-]+/[\w.-]+#\d+\z}
  DEFAULT_PORT = 47_321

  ACTIVE_STATES = %w[queued start-requested reviewing verdict-ready no-checkout].freeze
  DONE_STATES = %w[filed dropped taken dismissed].freeze
  CLOSE_TAB_STATES = %w[filed dismissed].freeze
  FILTERABLE_STATES = %w[queued start-requested no-checkout].freeze
  DEFAULT_FILTERS = { "show_bots" => false, "max_age_days" => nil }.freeze
  LEGEND = {
    "queued" => ["Queued", "waiting for you to click start"],
    "start-requested" => ["Starting", "start clicked; opens a review tab when a slot frees"],
    "reviewing" => ["Reviewing", "/review-pr is running in its tab"],
    "verdict-ready" => ["Verdict ready", "review done; read the verdict and file it from the tab"],
    "filed" => ["Filed", "your review is on GitHub; a new push or a reply sends it back to Queued"],
    "taken" => ["Taken", "a teammate reviewed it for the team"],
    "dropped" => ["Dropped", "closed, merged, back to draft, or request withdrawn"],
    "dismissed" => ["Dismissed", "you skipped it; stays hidden through new pushes until undismissed"],
    "no-checkout" => ["No checkout", "no `~/dev/<repo>` clone, so it can't start"],
  }.freeze

  Facts = Struct.new(
    :open, :requested, :head_sha, :reviewed_at_head, :taken_by, :checkout, :followup_due, :last_touch_at,
    keyword_init: true,
  )

  # Pure state machine: no gh, cmux, or filesystem access.
  module Transition
    module_function

    def call(entry, facts, verdict_ready: false, tab_open: true)
      state = entry && entry["state"]
      return(state && closed(state, facts)) unless facts.open
      return state if state == "dismissed"
      return "filed" if facts.reviewed_at_head && !awaiting_you?(entry, facts) && (state || facts.requested)
      return(facts.requested ? arrival(facts) : nil) if state.nil?

      case state
      when "verdict-ready"
        return withdrawn(facts) unless facts.requested

        facts.head_sha != entry["review_head"] ? "queued" : state
      when "filed"
        return "queued" if facts.followup_due

        facts.requested && facts.head_sha != entry["review_head"] ? "queued" : state
      when "reviewing"
        return "verdict-ready" if verdict_ready
        return state if tab_open

        facts.requested ? "queued" : withdrawn(facts)
      when "queued", "start-requested"
        facts.requested ? state : withdrawn(facts)
      when "no-checkout"
        facts.requested ? arrival(facts) : withdrawn(facts)
      else
        facts.requested ? arrival(facts) : state
      end
    end

    # A reply since your review, or a follow-up you started, holds a reviewed PR open until you next respond.
    def awaiting_you?(entry, facts)
      facts.followup_due || (entry&.dig("followup_at") && facts.last_touch_at.to_s < entry["followup_at"]) || false
    end

    # The custom cmux sidebar parses "<repo>#<n> <title>" to list reviews under the Reviews workspace.
    def tab_title(entry)
      title = entry["title"].to_s.strip
      title = "#{title[0, 59]}…" if title.length > 60
      "#{entry["repo"].split("/").last}##{entry["number"]} #{title}".strip
    end

    # Adopted reviews run in a checkout the user chose, so the desk never removes it.
    def desk_worktree?(entry)
      entry["spawned_at"] && !entry["adopted"]
    end

    # Another live tab already reviewing the PR keeps it; a tab that is gone, or this one, can take it over.
    def adopt_refusal(entry, surface, live)
      return unless entry && entry["state"] == "reviewing" && entry["surface"] && entry["surface"] != surface
      return if live && !live.include?(entry["surface"])

      "#{entry["key"]} is already being reviewed in #{entry["surface"]}; not adopting it."
    end

    def followup_window?(entry, now)
      entry["state_changed_at"] && now - Time.parse(entry["state_changed_at"]) < FOLLOWUP_WINDOW_SECONDS
    end

    def request_start(entry)
      entry["state"] == "queued" ? "start-requested" : entry["state"]
    end

    # A manual entry is one the user started from a PR link; it counts as requested while open and not a draft.
    def requested?(in_search:, manual:, draft:, counted:)
      (in_search || manual) && !draft && (counted || manual)
    end

    def adopt_manual(entry, key, now)
      base = entry || { "key" => key, "first_seen_at" => now.iso8601 }
      base.except("taken_by", "last_error").merge("manual" => true)
    end

    PR_URL = %r{\Ahttps?://(?:www\.)?github\.com/([\w.-]+)/([\w.-]+)/pull/(\d+)(?:/[^?#]*)?(?:[?#].*)?\z}

    def parse_target(str)
      match = PR_URL.match(str.to_s.strip) or return
      "#{match[1]}/#{match[2]}##{match[3]}"
    end

    # Only a review still in flight goes back; a tick may have dropped it meanwhile.
    def prepare_failed(entry, now)
      return entry unless entry["state"] == "reviewing"

      entry.except("surface").merge("state" => "queued", "last_error" => PREPARE_ERROR,
                                    "state_changed_at" => now.iso8601)
    end

    # An unknown listing (nil) counts as open: requeueing a live review is worse than missing a closed one.
    def tab_open?(entry, live_surfaces)
      live_surfaces.nil? || live_surfaces.include?(entry["surface"])
    end

    def tabs_to_close(entries, live_surfaces)
      return [] if live_surfaces.nil?

      entries
        .select { |e| CLOSE_TAB_STATES.include?(e["state"]) && live_surfaces.include?(e["surface"]) }
        .map { |e| e["key"] }
    end

    # Only worktrees the desk opened a review in, once that tab is gone; a dirty one fails removal and stays.
    def worktrees_to_remove(entries)
      entries
        .select { |e| e["remove_worktree"] && DONE_STATES.include?(e["state"]) && !e["surface"] }
        .map { |e| e["key"] }
    end

    # GitHub clears a review request once it's answered; keep who asked.
    def requested_by(entry, direct, teams)
      return { "direct" => direct, "teams" => teams } if direct || teams.any?

      { "direct" => entry["direct"], "teams" => entry["teams"] || [] }
    end

    # Mixed requests get the general review; only a migration-team-only request gets the migration review.
    def review_prompt(entry)
      if entry["followup_at"]
        "/review-pr #{entry["number"]} low --desk --followup"
      elsif !entry["direct"] && entry["teams"] == [MIGRATION_TEAM]
        "/review-migration-pr #{entry["number"]} --desk"
      else
        "/review-pr #{entry["number"]} low --desk"
      end
    end

    def repo_lock_path(repo)
      File.join(REPO_LOCK_DIR, "#{repo.tr("/", "-")}.lock")
    end

    def spawn_plan(entries, max_concurrent)
      slots = max_concurrent - entries.count { |e| e["state"] == "reviewing" }
      return [] if slots <= 0

      entries
        .select { |e| e["state"] == "start-requested" }
        .sort_by { |e| e["start_requested_at"].to_s }
        .first(slots)
        .map { |e| e["key"] }
    end

    def bot_author?(author)
      return false unless author

      login = author["login"].to_s
      author["type"] == "Bot" || author["__typename"] == "Bot" || author["is_bot"] == true ||
        login.end_with?("[bot]") || login.start_with?("app/")
    end

    # In-flight and recently finished rows stay visible whatever the filters say.
    def hidden_reasons(entry, filters, now)
      return [] unless FILTERABLE_STATES.include?(entry["state"])

      reasons = []
      reasons << :bot if entry["bot"] && !filters["show_bots"]
      max_age = filters["max_age_days"]
      aged = max_age && !entry["manual"] && !entry["followup_at"] && entry["created_at"]
      reasons << :age if aged && now - Time.parse(entry["created_at"]) > max_age * 86_400
      reasons
    end

    def visible?(entry, filters, now)
      hidden_reasons(entry, filters, now).empty?
    end

    def parse_max_age(value)
      return nil if value == "off"

      days = value.to_s.delete_suffix("d")
      raise ArgumentError, "max-age takes a number of days or 'off'" unless days.match?(/\A\d+\z/)

      days.to_i
    end

    def arrival(facts)
      facts.checkout ? "queued" : "no-checkout"
    end

    # Only claude.ai links render: the verdict file is model-written and lands in the dashboard as markdown.
    def artifact_url(lines)
      url = lines.grep(/\Aartifact:/).first&.split(":", 2)&.last&.strip
      url if url&.match?(%r{\Ahttps://claude\.ai/[\w/-]+\z})
    end

    def withdrawn(facts)
      facts.taken_by ? "taken" : "dropped"
    end

    # A merge often lands within a tick of the approval, so a closed PR still credits whoever reviewed it.
    def closed(state, facts)
      return state if %w[filed taken dropped].include?(state)

      facts.reviewed_at_head ? "filed" : withdrawn(facts)
    end
  end

  # Pure request routing for the watcher's local listener.
  module Http
    module_function

    START_PATH = %r{\A/start/([\w.-]+)/([\w.-]+)/(\d+)\z}
    DISMISS_PATH = %r{\A/(dismiss|undismiss)/([\w.-]+)/([\w.-]+)/(\d+)\z}
    MAX_AGE_PATH = %r{\A/max-age/([1-9]\d*)\z}

    def route(request_line, token)
      method, target = request_line.to_s.split(" ", 3)
      return [:bad_request] unless method == "GET" && target&.start_with?("/")

      path, query = target.split("?", 2)
      return [:forbidden] unless token_matches?(query_param(query, "t"), token)

      case path
      when "/start-all" then [:start_all]
      when "/refresh" then [:refresh]
      when "/bots/on", "/bots/off" then [:bots, path == "/bots/on"]
      when "/max-age/off" then [:max_age, nil]
      when MAX_AGE_PATH then [:max_age, Regexp.last_match(1).to_i]
      when START_PATH then [:start, "#{Regexp.last_match(1)}/#{Regexp.last_match(2)}##{Regexp.last_match(3)}"]
      when DISMISS_PATH
        match = Regexp.last_match
        [match[1].to_sym, "#{match[2]}/#{match[3]}##{match[4]}"]
      else [:not_found]
      end
    end

    # The immediate page for routes whose work runs after the response; nil means answer synchronously.
    def ack(route)
      case route.first
      when :start
        repo, number = route.last.split("#")
        ["Starting #{repo.split("/").last}##{number}; its review tab opens in a moment.",
         "https://github.com/#{repo}/pull/#{number}"]
      when :start_all then ["Starting every queued PR; the dashboard updates in a moment.", nil]
      when :refresh then ["Refreshing from GitHub; the dashboard updates in a few seconds.", nil]
      end
    end

    def request_line(env)
      query = env["QUERY_STRING"].to_s
      "#{env["REQUEST_METHOD"]} #{env["PATH_INFO"]}#{"?#{query}" unless query.empty?} HTTP/1.1"
    end

    def url(info, path)
      "http://127.0.0.1:#{info["port"]}#{path}?t=#{info["token"]}"
    end

    def query_param(query, name)
      URI.decode_www_form(query.to_s).to_h[name]
    rescue ArgumentError
      nil
    end

    def token_matches?(given, token)
      return false if given.to_s.empty? || token.to_s.empty? || given.bytesize != token.bytesize

      given.bytes.zip(token.bytes).sum { |a, b| a ^ b }.zero?
    end
  end

  # Pure dashboard fragments; `listener` is the live listener's info, or nil for command-text fallbacks.
  module Dashboard
    module_function

    AGE_CHOICES = [7, 30, nil].freeze

    def filter_line(entries, filters, now, listener)
      reasons = entries.map { |e| Transition.hidden_reasons(e, filters, now) }
      days = filters["max_age_days"]
      counts = []
      counts << "#{reasons.count { |r| r.include?(:bot) }} bot PRs" unless filters["show_bots"]
      counts << "#{reasons.count { |r| r.include?(:age) }} older than #{days}d" if days
      overlap = "; a PR matching both counts once" if counts.size > 1
      hidden = counts.empty? ? "none" : "#{reasons.count(&:any?)} (#{counts.join(" · ")}#{overlap})"
      "Hidden: #{hidden} — #{listener ? filter_links(filters, listener) : filter_commands(filters)}"
    end

    def filter_links(filters, listener)
      bots = if filters["show_bots"]
        "**shown** / [hide](#{Http.url(listener, "/bots/off")})"
      else
        "[show](#{Http.url(listener, "/bots/on")}) / **hidden**"
      end
      current = filters["max_age_days"]
      ages = (AGE_CHOICES | [current]).sort_by { |d| d || Float::INFINITY }.map do |d|
        label = d ? "#{d}d" : "all"
        d == current ? "**#{label}**" : "[#{label}](#{Http.url(listener, "/max-age/#{d || "off"}")})"
      end
      "[refresh now](#{Http.url(listener, "/refresh")}) · bots: #{bots} · age: #{ages.join(" · ")}"
    end

    def filter_commands(filters)
      show = []
      show << "bots on" unless filters["show_bots"]
      show << "max-age off" if filters["max_age_days"]
      toggles = []
      toggles << "show: #{command_list(show)}" if show.any?
      toggles << "hide: #{command_list(["bots off"])}" if filters["show_bots"]
      toggles.join(" · ")
    end

    def command_list(args)
      args.map { |a| "`review-desk.rb #{a}`" }.join(" · ")
    end
  end

  class GhError < StandardError; end

  class Desk
    SEARCH_FIELDS = "number,repository,isDraft,author"
    PR_FIELDS = <<~GRAPHQL.tr("\n", " ")
      number title url state isDraft createdAt baseRefName headRefName headRefOid author { __typename login }
      reviewRequests(first: 30) { nodes { requestedReviewer {
        __typename ... on User { login } ... on Team { slug organization { login } } } } }
      latestReviews(first: 30) { nodes { author { __typename login } state submittedAt commit { oid } } }
      reviews(last: 30) { nodes { author { __typename login } state submittedAt commit { oid } } }
      comments(last: 30) { nodes { author { __typename login } createdAt } }
    GRAPHQL
    GRAPHQL_CHUNK = 25

    attr_reader :username, :max_concurrent, :teams_filter, :dry_run

    def initialize(username:, max_concurrent: 3, teams_filter: [], dry_run: false, workspace: nil)
      @username = username
      @max_concurrent = max_concurrent
      @teams_filter = teams_filter
      @dry_run = dry_run
      @workspace_override = workspace
      @cmux_warned = false
      @lock_mutex = Mutex.new
    end

    def watch(interval, port: DEFAULT_PORT)
      $stdout.sync = true
      load_falcon
      endpoint, bound = open_listener(port)
      @token = SecureRandom.hex(16)
      locked do |state|
        state["workspace_ref"] = @workspace_override || ENV["CMUX_WORKSPACE_ID"] || state["workspace_ref"]
        state["listener"] = { "port" => port, "token" => @token, "pid" => Process.pid }
      end
      Thread.new { serve(endpoint, bound) }
      loop do
        tick
        sleep interval
      end
    end

    # Fetch outside the lock so start clicks never wait on GitHub; merge into a fresh read of state.
    # Filters are read under the lock so a filter click made mid-fetch isn't rendered over. Returns fetch success.
    def tick
      snapshot = load_state
      teams = fetch_teams
      @my_teams = teams || snapshot["my_teams"] || []
      fetched = begin
        candidates = search_requested
        [candidates, fetch_facts(candidates, snapshot["prs"])]
      rescue GhError => e
        warn "[#{Time.now.utc.iso8601}] gh failed, keeping previous state: #{e.message}"
        nil
      end
      removals = locked do |state|
        @filters = filters
        state["my_teams"] = teams if teams
        fetched ? merge_tick(state, *fetched) : render(state, Time.now.utc)
      end
      remove_worktrees(removals) if fetched
      !fetched.nil?
    end

    def start(targets, all: false, again: false)
      return start_all if all

      snapshot = load_state["prs"]
      targets.each do |target|
        url_key = Transition.parse_target(target)
        tracked = tracked_key(snapshot, target)
        done = !tracked || DONE_STATES.include?(snapshot.dig(tracked, "state"))
        if (url_key || (again && tracked)) && done
          puts start_manual(tracked || url_key, again: again)
        elsif tracked
          puts start_one(tracked).first
        end
      end
    end

    # A /review-pr session started by hand joins the desk as a manual review in the tab it runs in.
    def adopt(target)
      key = Transition.parse_target(target) || (target if target.match?(FULL_REF)) ||
            tracked_key(load_state["prs"], target)
      return "Give adopt a PR URL or owner/repo#n." unless key

      here = cmux_json("identify")&.dig("caller")
      return "Not running in a cmux tab; nothing to adopt." unless here&.dig("surface_ref")

      @filters = filters
      @my_teams ||= load_state["my_teams"] || []
      raw = begin
        fetch_chunk([key])[key]
      rescue GhError => e
        return "Could not fetch #{key}: #{e.message}"
      end
      return "#{key} was not found on GitHub." unless raw

      reason = closed_reason(raw[:pr])
      return "#{key} is #{reason}; not adopting it." if reason

      key = Transition.parse_target(raw[:pr]["url"]) || key
      surface = here["surface_ref"]
      entry = nil
      message = locked do |state|
        old = state["prs"][key]
        refusal = Transition.adopt_refusal(old, surface, live_surfaces(state))
        next refusal if refusal
        next "#{key} is already on the desk in this tab." if old&.dig("surface") == surface

        now = Time.now.utc
        retire_verdict(old) if %w[verdict-ready filed].include?(old&.dig("state"))
        entry = state["prs"][key] = ACTIVE_STATES.include?(old&.dig("state")) ? old : Transition.adopt_manual(old, key, now)
        refresh_entry(entry, raw, build_facts(raw, false, manual: true), nil)
        entry.delete("remove_worktree")
        entry["followup_at"] ||= now.iso8601 if raw[:reviewed_at_head]
        entry.merge!(
          "state" => "reviewing", "surface" => surface, "review_head" => entry["head_sha"], "adopted" => true,
          "spawned_at" => now.iso8601, "state_changed_at" => now.iso8601,
        )
        rerender(state)
        "Adopted #{key} into the review desk; verdict file: #{verdict_path(entry)}"
      end
      cmux("rename-tab", "--workspace", here["workspace_ref"], "--surface", surface, Transition.tab_title(entry)) if entry
      message
    end

    # State is saved before the tab closes: dismiss may run from inside the tab it closes.
    # An unknown tab listing keeps the surface so the next tick closes it.
    def dismiss(target)
      key = nil
      snapshot = nil
      message = locked do |state|
        key = tracked_key(state["prs"], target)
        entry = key && state["prs"][key]
        next "#{target} isn't on the review desk; nothing to dismiss." unless entry
        next "#{short_ref(entry)} is #{entry["state"]}; nothing to dismiss." if DONE_STATES.include?(entry["state"])

        entry.merge!("state" => "dismissed", "state_changed_at" => Time.now.utc.iso8601)
        entry["remove_worktree"] = true if Transition.desk_worktree?(entry)
        rerender(state)
        snapshot = state
        "Dismissed #{short_ref(entry)}; the dashboard updated."
      end
      close_dismissed_tab(snapshot, key) if snapshot&.dig("prs", key, "surface")
      message
    end

    def undismiss(target)
      locked do |state|
        key = tracked_key(state["prs"], target)
        entry = key && state["prs"][key]
        next "#{target} isn't on the review desk; nothing to undismiss." unless entry
        next "#{short_ref(entry)} is #{entry["state"]}, not dismissed." unless entry["state"] == "dismissed"

        entry.merge!("state" => "queued", "state_changed_at" => Time.now.utc.iso8601)
        entry.delete("remove_worktree")
        rerender(state)
        "#{short_ref(entry)} restored to Queued; the dashboard updated."
      end
    end

    def bots(mode)
      return puts("Bot PRs are #{filters["show_bots"] ? "shown" : "hidden"}.") unless %w[on off].include?(mode)

      update_filters("show_bots" => mode == "on")
      puts "Bot PRs #{mode == "on" ? "shown" : "hidden"}."
      tick
    end

    def max_age(value)
      if value.nil? || value == "status"
        days = filters["max_age_days"]
        return puts(days ? "Showing PRs created in the last #{days}d." : "Showing PRs of all ages.")
      end

      days = Transition.parse_max_age(value)
      update_filters("max_age_days" => days)
      puts(days ? "Hiding PRs created more than #{days}d ago." : "Showing PRs of all ages.")
      tick
    end

    def prune(yes:)
      state = load_state
      entries = state["prs"].values.select { |e| DONE_STATES.include?(e["state"]) }
      commands = entries.filter_map { |e| prune_command(e) }
      if commands.empty?
        puts "Nothing to prune."
        return
      end

      commands.each do |cmd|
        puts cmd.join(" ")
        next unless yes

        _, err, status = Open3.capture3(*cmd)
        warn "  failed: #{err.strip}" unless status.success?
      end
      puts "", "Re-run with --yes to remove these worktrees." unless yes
    end

    # Concurrent `wt switch` runs in one repo race on .git/config; flock frees itself if the tab dies.
    def prepare(key)
      repo, number = key.split("#")
      FileUtils.mkdir_p(REPO_LOCK_DIR)
      created = File.open(Transition.repo_lock_path(repo), File::RDWR | File::CREAT) do |lock|
        lock.flock(File::LOCK_EX)
        point_gh_default(repo)
        timed("prepare #{key}") { system("wt", "-C", checkout_dir(repo), "switch", "pr:#{number}", "--no-cd") }
      end
      return true if created

      locked do |state|
        state["prs"][key] = Transition.prepare_failed(state["prs"][key], Time.now.utc) if state["prs"][key]
        render(state, Time.now.utc)
      end
      puts "#{key} went back to Queued; start it again from the dashboard."
      false
    end

    private

    # `wt switch pr:N` looks PRs up in gh's default repo, which a fork clone may point at upstream.
    def point_gh_default(repo)
      dir = checkout_dir(repo)
      current, = Open3.capture3("gh", "repo", "set-default", "--view", chdir: dir)
      return if current.strip.casecmp?(repo)

      puts "Pointing gh's default repo in #{dir} at #{repo} (was #{current.strip.empty? ? "unset" : current.strip})"
      system("gh", "repo", "set-default", repo, chdir: dir, out: File::NULL)
    end

    # Tabs are listed under the state lock, so a start click can't spawn one between listing and transitions.
    def merge_tick(state, candidates, facts_by_key)
      now = Time.now.utc
      live = live_surfaces(state) if state["prs"].values.any? { |e| e["surface"] }
      arrivals = apply_transitions(state["prs"], candidates, facts_by_key, now, live)
      close_filed_tabs(state, live)
      notify_arrivals(state, arrivals)
      state["last_tick_at"] = now.iso8601
      spawn_and_render(state, now)
      puts "[#{now.getlocal.strftime("%H:%M")}] #{summary_line(visible_entries(state, now)).delete("*")}"
      Transition.worktrees_to_remove(state["prs"].values)
                .map { |key| state["prs"][key].slice("key", "repo", "head_ref") }
    end

    # Detached: listener clicks run ticks, and a hook-running `wt remove` would hold the page. One try each.
    def remove_worktrees(entries)
      return if entries.empty? || dry_run

      locked { |state| entries.each { |e| state["prs"][e["key"]]&.delete("remove_worktree") } }
      entries.each do |entry|
        cmd = prune_command(entry) or next
        puts "  removing worktree #{entry["head_ref"]}"
        Process.detach(Process.spawn(*cmd, "-y", in: File::NULL, pgroup: true))
      end
    end

    def spawn_and_render(state, now)
      spawn_pending(state, now)
      render(state, now)
      set_status(state)
    end

    # Returns [message, pr_url]. The PR check runs before the lock so a slow gh call never blocks a tick.
    def start_one(key)
      @filters = filters
      live = timed("  check_pr #{key}") { check_pr(key) } if load_state["prs"].dig(key, "state") == "queued"
      waiting = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      locked do |state|
        log_timing("  lock wait", Process.clock_gettime(Process::CLOCK_MONOTONIC) - waiting)
        entry = state["prs"][key]
        next ["Not tracking #{key}.", nil] unless entry

        refusal = live && live_refusal(entry, live)
        if refusal
          render(state, Time.now.utc)
          next [refusal, entry["url"]]
        end

        entry["head_sha"] = live["headRefOid"] if live&.dig("headRefOid")
        unless mark_start(entry)
          next ["#{short_ref(entry)} is #{entry["state"]}; only queued PRs can be started.", entry["url"]]
        end

        timed("  spawn+render") { spawn_and_render(state, Time.now.utc) }
        ["Started #{short_ref(entry)} (#{start_outcome(entry)}).", entry["url"]]
      end
    end

    # Untracked or finished PRs started from a link; a key a tick has since made active falls back to start_one.
    def start_manual(key, again: false)
      @filters = filters
      @my_teams ||= load_state["my_teams"] || []
      raw = begin
        fetch_chunk([key])[key]
      rescue GhError => e
        return "Could not fetch #{key}: #{e.message}"
      end
      return "#{key} was not found on GitHub." unless raw

      reason = closed_reason(raw[:pr])
      return "#{raw[:repo].split("/").last}##{raw[:pr]["number"]} is #{reason}; not starting it." if reason
      if raw[:reviewed_at_head] && !raw[:followup_due] && !again
        return "You already reviewed #{key} at its current head and nobody has replied since; " \
               "`start --again` reopens it as a follow-up."
      end

      key = Transition.parse_target(raw[:pr]["url"]) || key
      facts = build_facts(raw, false, manual: true)
      message = locked do |state|
        old = state["prs"][key]
        next if old && !DONE_STATES.include?(old["state"])

        now = Time.now.utc
        entry = state["prs"][key] = Transition.adopt_manual(old, key, now)
        refresh_entry(entry, raw, facts, nil)
        enter_state(entry, entry["state"], Transition.arrival(facts), facts, now)
        entry["followup_at"] ||= now.iso8601 if raw[:reviewed_at_head]
        started = mark_start(entry)
        spawn_and_render(state, now)
        next "Started #{short_ref(entry)} (#{start_outcome(entry)})." if started

        "#{short_ref(entry)} is #{entry["state"]}; only queued PRs can be started."
      end
      message || start_one(key).first
    end

    def start_all
      @filters = filters
      locked do |state|
        started = startable_keys(state["prs"]).count { |key| mark_start(state["prs"][key]) }
        spawn_and_render(state, Time.now.utc)
        "Started #{started} queued PR#{"s" unless started == 1}.".tap { |message| puts message }
      end
    end

    def check_pr(key)
      repo, number = key.split("#")
      owner, name = repo.split("/", 2)
      query = "query { repository(owner: #{owner.to_json}, name: #{name.to_json}) " \
              "{ pullRequest(number: #{number.to_i}) { state isDraft headRefOid } } }"
      graphql(query).dig("repository", "pullRequest")
    rescue GhError => e
      warn "Could not check #{key} (#{e.message}); starting from cached state."
      nil
    end

    def closed_reason(pr)
      if pr["state"] != "OPEN" then pr["state"].downcase
      elsif pr["isDraft"] then "a draft"
      end
    end

    def live_refusal(entry, live)
      reason = closed_reason(live)
      return unless reason

      entry.delete("last_error")
      entry.merge!("state" => "dropped", "state_changed_at" => Time.now.utc.iso8601)
      "#{short_ref(entry)} is #{reason}; not starting it."
    end

    def apply_transitions(entries, candidates, facts_by_key, now, live_surfaces)
      arrivals = 0
      facts_by_key.each do |key, raw|
        entry = entries[key]
        facts = build_facts(raw, candidates.include?(key), manual: entry&.dig("manual"))
        verdict_ready = entry ? verdict_ready?(entry) : false
        tab_open = entry ? Transition.tab_open?(entry, live_surfaces) : true
        new_state = Transition.call(entry, facts, verdict_ready: verdict_ready, tab_open: tab_open)
        next if new_state.nil?

        entry ||= entries[key] = { "key" => key, "first_seen_at" => now.iso8601 }
        old_state = entry["state"]
        refresh_entry(entry, raw, facts, candidates[key])
        next if new_state == old_state

        enter_state(entry, old_state, new_state, facts, now)
        arrivals += 1 if new_state == "queued" && Transition.visible?(entry, @filters, now)
      end
      arrivals
    end

    def enter_state(entry, old_state, new_state, facts, now)
      entry.delete("last_error")
      entry["remove_worktree"] = true if DONE_STATES.include?(new_state) && Transition.desk_worktree?(entry)
      entry.delete("followup_at") if DONE_STATES.include?(new_state)
      case new_state
      when "queued"
        retire_verdict(entry) if %w[verdict-ready filed].include?(old_state)
        entry.delete("surface")
        entry.delete("remove_worktree")
        if !facts.reviewed_at_head then entry.delete("followup_at")
        elsif facts.followup_due then entry["followup_at"] ||= now.iso8601
        end
        entry["last_error"] = TAB_CLOSED_ERROR if old_state == "reviewing"
      when "verdict-ready"
        entry["review_head"] = verdict_head(entry) || entry["review_head"]
        announce_verdict(entry)
      when "filed"
        entry["review_head"] = facts.head_sha
      when "taken"
        entry["taken_by"] = facts.taken_by
      end
      entry["state"] = new_state
      entry["state_changed_at"] = now.iso8601
    end

    def refresh_entry(entry, raw, facts, search_author)
      pr = raw[:pr]
      entry.merge!(
        "bot" => Transition.bot_author?(search_author) || Transition.bot_author?(pr["author"]),
        "repo" => raw[:repo],
        "number" => pr["number"],
        "title" => pr["title"],
        "url" => pr["url"],
        "author" => pr.dig("author", "login"),
        "base" => pr["baseRefName"],
        "default_branch" => raw[:default_branch],
        "head_ref" => pr["headRefName"],
        "head_sha" => facts.head_sha,
        "created_at" => pr["createdAt"],
        **Transition.requested_by(entry, raw[:direct], raw[:teams]),
      )
    end

    def build_facts(raw, in_search, manual: false)
      pr = raw[:pr]
      counted = teams_filter.empty? || raw[:direct] || raw[:teams].intersect?(teams_filter)
      requested = Transition.requested?(
        in_search: in_search, manual: manual || raw[:followup_due], draft: pr["isDraft"], counted: counted,
      )
      Facts.new(
        open: pr["state"] == "OPEN",
        requested: requested,
        head_sha: pr["headRefOid"],
        reviewed_at_head: raw[:reviewed_at_head],
        taken_by: raw[:taken_by],
        checkout: Dir.exist?(checkout_dir(raw[:repo])),
        followup_due: raw[:followup_due],
        last_touch_at: raw[:last_touch_at],
      )
    end

    def mark_start(entry)
      new_state = Transition.request_start(entry)
      if new_state == entry["state"]
        warn "#{entry["key"]} is #{entry["state"]}; only queued PRs can be started."
        return false
      end

      entry["state"] = new_state
      entry["start_requested_at"] = Time.now.utc.iso8601
      entry.delete("last_error")
      puts "#{entry["key"]} → start-requested"
      true
    end

    def startable_keys(entries)
      now = Time.now.utc
      entries.select { |_, e| e["state"] == "queued" && Transition.visible?(e, filters, now) }.keys
    end

    def tracked_key(entries, target)
      url_key = Transition.parse_target(target)
      url_key ? entries.keys.find { |k| k.casecmp?(url_key) } : resolve(entries, target)
    end

    def resolve(entries, target)
      matches = entries.keys.select do |key|
        key.casecmp?(target) ||
          key.split("/", 2).last.casecmp?(target) ||
          key.end_with?("##{target.delete_prefix("#")}")
      end
      return matches.first if matches.size == 1

      warn(matches.empty? ? "No tracked PR matches #{target}." : "#{target} is ambiguous: #{matches.join(", ")}")
      nil
    end

    # --- GitHub ---

    def search_requested
      output = gh!(
        "search", "prs",
        "--review-requested=#{username}",
        "--state=open",
        "--archived=false",
        "--limit", "200",
        "--json", SEARCH_FIELDS,
      )
      parse_json(output)
        .reject { |pr| pr["isDraft"] || pr.dig("author", "login")&.casecmp?(username) }
        .to_h { |pr| ["#{pr.dig("repository", "nameWithOwner")}##{pr["number"]}", pr["author"] || {}] }
    end

    def fetch_teams
      output, status = Open3.capture2(
        "gh", "api", "user/teams", "--paginate",
        "--jq", ".[] | .organization.login + \"/\" + .slug",
      )
      return output.split("\n") if status.success?

      warn "Could not list your teams; using the cached list."
      nil
    end

    def fetch_facts(candidates, entries)
      # An open tab keeps a done PR fetched, so filing from it is still seen; filed PRs stay fetched to catch replies.
      now = Time.now.utc
      tracked = entries.select do |_, e|
        ACTIVE_STATES.include?(e["state"]) || e["surface"] || (e["state"] == "filed" && Transition.followup_window?(e, now))
      end.keys
      keys = (candidates.keys + tracked).uniq
      keys.each_slice(GRAPHQL_CHUNK).each_with_object({}) do |chunk, facts|
        facts.merge!(fetch_chunk(chunk))
      end
    end

    def fetch_chunk(keys)
      by_repo = keys.group_by { |key| key.split("#").first }
      fragments = by_repo.each_with_index.map do |(repo, repo_keys), ri|
        owner, name = repo.split("/", 2)
        prs = repo_keys.each_with_index.map do |key, pi|
          "p#{pi}: pullRequest(number: #{key.split("#").last.to_i}) { #{PR_FIELDS} }"
        end
        "r#{ri}: repository(owner: #{owner.to_json}, name: #{name.to_json}) " \
          "{ defaultBranchRef { name } #{prs.join(" ")} }"
      end
      data = graphql("query { #{fragments.join(" ")} }")

      by_repo.each_with_index.each_with_object({}) do |((repo, repo_keys), ri), facts|
        repo_data = data["r#{ri}"] or next
        repo_keys.each_with_index do |key, pi|
          pr = repo_data["p#{pi}"] or next
          facts[key] = summarize(repo, pr, repo_data.dig("defaultBranchRef", "name"))
        end
      end
    end

    def summarize(repo, pr, default_branch)
      reviewers = pr.dig("reviewRequests", "nodes").map { |n| n["requestedReviewer"] }.compact
      team_requests = reviewers.select { |r| r["__typename"] == "Team" }
      mine = team_requests.select { |t| @my_teams.include?("#{t.dig("organization", "login")}/#{t["slug"]}") }
      submitted = pr.dig("latestReviews", "nodes").reject { |r| %w[PENDING DISMISSED].include?(r["state"]) }
      author = pr.dig("author", "login")
      mine_reviews, others = submitted.partition { |r| r.dig("author", "login")&.casecmp?(username) }
      latest_other = others
        .reject { |r| r.dig("author", "login") == author || Transition.bot_author?(r["author"]) }
        .max_by { |r| r["submittedAt"].to_s }

      {
        repo: repo,
        pr: pr,
        default_branch: default_branch,
        direct: reviewers.any? { |r| r["login"]&.casecmp?(username) },
        teams: (mine.empty? ? team_requests : mine).map { |t| t["slug"] },
        reviewed_at_head: mine_reviews.any? { |r| r.dig("commit", "oid") == pr["headRefOid"] },
        taken_by: latest_other && "#{latest_other.dig("author", "login")} (#{review_state_label(latest_other)})",
        **followup(pr, mine_reviews),
      }
    end

    # Thread replies arrive as reviews, so reviews plus PR comments cover every reply; an approval of this head ends it.
    def followup(pr, mine_reviews)
      reviews = pr.dig("reviews", "nodes").to_a.reject { |r| r["state"] == "PENDING" }
      events = reviews.map { |r| [r["author"], r["submittedAt"]] } +
               pr.dig("comments", "nodes").to_a.map { |c| [c["author"], c["createdAt"]] }
      mine, others = events.partition { |author, _| author&.dig("login")&.casecmp?(username) }
      last_touch = (mine.map(&:last) + mine_reviews.map { |r| r["submittedAt"] }).compact.max
      last_other = others.reject { |author, _| Transition.bot_author?(author) }.map(&:last).compact.max
      approved = (reviews.select { |r| r.dig("author", "login")&.casecmp?(username) } + mine_reviews)
        .any? { |r| r["state"] == "APPROVED" && r.dig("commit", "oid") == pr["headRefOid"] }

      { last_touch_at: last_touch, followup_due: !approved && !!last_touch && !!last_other && last_other > last_touch }
    end

    def review_state_label(review)
      review["state"].downcase.tr("_", " ")
    end

    # A deleted or inaccessible PR makes gh exit non-zero but still returns data for the rest.
    def graphql(query)
      output, err, status = Open3.capture3("gh", "api", "graphql", "-f", "query=#{query}")
      data = begin
        JSON.parse(output)["data"]
      rescue JSON::ParserError
        nil
      end
      raise GhError, "gh api graphql: #{err.strip[0, 200]}" unless data

      warn "gh api graphql reported errors: #{err.strip[0, 200]}" unless status.success?
      data
    end

    def gh!(*args)
      output, err, status = Open3.capture3("gh", *args)
      raise GhError, "gh #{args.first(2).join(" ")}: #{err.strip[0, 200]}" unless status.success?

      output
    end

    def parse_json(output)
      JSON.parse(output)
    rescue JSON::ParserError => e
      raise GhError, "unparseable gh output: #{e.message[0, 120]}"
    end

    # --- Verdicts ---

    def verdict_path(entry)
      File.join(VERDICT_DIR, "#{entry["key"].tr("/#", "--")}.md")
    end

    def verdict_ready?(entry)
      path = verdict_path(entry)
      File.exist?(path) && entry["spawned_at"] && File.mtime(path) >= Time.parse(entry["spawned_at"])
    end

    def verdict_head(entry)
      head = File.foreach(verdict_path(entry)).first(5).grep(/\Ahead:/).first&.split(":", 2)&.last&.strip
      head if head&.match?(/\A\h{40}\z/)
    end

    def verdict_label(entry)
      line = File.foreach(verdict_path(entry)).first(5).grep(/\Averdict:/).first
      line&.split(":", 2)&.last&.strip
    rescue Errno::ENOENT
      nil
    end

    def verdict_artifact(entry)
      Transition.artifact_url(File.foreach(verdict_path(entry)).first(5))
    rescue Errno::ENOENT
      nil
    end

    def retire_verdict(entry)
      path = verdict_path(entry)
      return unless File.exist?(path)

      stale = path.sub(/\.md\z/, "-#{entry["review_head"].to_s[0, 7]}.md")
      File.rename(path, stale)
      entry["stale_verdict"] = stale
    end

    # --- Spawning ---

    def spawn_pending(state, now)
      plan = Transition.spawn_plan(state["prs"].values, max_concurrent)
      return if plan.empty?
      return warn("Dry run: would start #{plan.join(", ")}") if dry_run
      return unless cmux_available?(state)

      plan.each do |key|
        entry = state["prs"][key]
        surface = spawn_tab(state, entry)
        next unless surface

        entry.merge!(
          "state" => "reviewing", "surface" => surface, "review_head" => entry["head_sha"],
          "spawned_at" => now.iso8601, "state_changed_at" => now.iso8601,
        )
        entry.delete("adopted")
      end
    end

    def spawn_tab(state, entry)
      workspace = state["workspace_ref"]
      command = review_command(entry)
      pane = state["review_pane"] if pane_exists?(workspace, state["review_pane"])
      args = if pane
        ["new-surface", "--workspace", workspace, "--pane", pane, "--type", "terminal"]
      else
        ["new-pane", "--workspace", workspace, "--type", "terminal", "--direction", "right"]
      end
      result = cmux_json(*args, "--command", command, "--focus", "false")
      return warn("Could not open a review tab for #{entry["key"]}") unless result

      state["review_pane"] = result["pane_ref"]
      cmux("rename-tab", "--workspace", workspace, "--surface", result["surface_ref"], Transition.tab_title(entry))
      result["surface_ref"]
    end

    def review_command(entry)
      prompt = Transition.review_prompt(entry)
      pull = worktree_exists?(entry) ? "git pull --ff-only && " : ""
      stamp = "printf '%s launch %s\\n' \"$(date +%T)\" #{sh_quote(entry["key"])} >> #{sh_quote(TIMING_LOG)}; "
      run = "-x sh -- -c #{sh_quote("#{pull}#{stamp}exec claude --model opus #{sh_quote(prompt)}")}"
      "#{sh_quote(RbConfig.ruby)} #{sh_quote(SCRIPT_PATH)} prepare #{sh_quote(entry["key"])} && " \
        "cd #{sh_quote(checkout_dir(entry["repo"]))} && " \
        "wt switch pr:#{entry["number"]} #{run}"
    end

    def timed(label)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      yield
    ensure
      log_timing(label, Process.clock_gettime(Process::CLOCK_MONOTONIC) - started)
    end

    def log_timing(label, seconds)
      line = format("%s %s %.2fs", Time.now.strftime("%T"), label, seconds)
      puts line
      File.open(TIMING_LOG, "a") { |f| f.puts(line) }
    rescue SystemCallError
      nil
    end

    def worktree_exists?(entry)
      return false unless entry["head_ref"]

      output, status = Open3.capture2("git", "-C", checkout_dir(entry["repo"]), "worktree", "list", "--porcelain")
      status.success? && output.include?("branch refs/heads/#{entry["head_ref"]}\n")
    end

    def prune_command(entry)
      return unless worktree_exists?(entry)

      ["wt", "-C", checkout_dir(entry["repo"]), "remove", entry["head_ref"]]
    end

    # --- cmux ---

    def cmux_available?(state)
      reason = if dry_run then "dry run"
      elsif ENV["CMUX_SOCKET_PATH"].to_s.empty? then "CMUX_SOCKET_PATH is unset"
      elsif !command_on_path?("cmux") then "cmux is not on PATH"
      elsif state["workspace_ref"].to_s.empty? then "no Reviews workspace recorded (run watch, or pass --workspace)"
      end
      return true unless reason

      warn "Skipping cmux calls: #{reason}." unless @cmux_warned
      @cmux_warned = true
      false
    end

    def command_on_path?(name)
      ENV["PATH"].to_s.split(File::PATH_SEPARATOR).any? { |dir| File.executable?(File.join(dir, name)) }
    end

    def cmux(*args)
      _, err, status = Open3.capture3({ "CMUX_QUIET" => "1" }, "cmux", *args)
      warn "cmux #{args.first} failed: #{err.strip}" unless status.success?
      status.success?
    end

    def cmux_json(*args)
      output, err, status = Open3.capture3({ "CMUX_QUIET" => "1" }, "cmux", "--json", *args)
      return JSON.parse(output) if status.success?

      warn "cmux #{args.first} failed: #{err.strip}"
      nil
    rescue JSON::ParserError
      nil
    end

    # Every window counts because the user may move a review tab; any failed listing returns nil.
    def live_surfaces(state)
      return unless cmux_available?(state)

      windows = cmux_json("list-windows") or return
      windows.flat_map do |window|
        listing = cmux_json("list-workspaces", "--window", window["id"]) or return
        listing["workspaces"].flat_map do |workspace|
          panes = cmux_json("list-panes", "--workspace", workspace["id"]) or return
          panes["panes"].flat_map { |p| p["surface_refs"] or return }
        end
      end
    end

    # A known listing (only when cmux is available) settles every filed or dismissed tab: closed now, or already gone.
    def close_filed_tabs(state, live)
      return if live.nil?

      entries = state["prs"].values
      workspace = state["workspace_ref"]
      Transition.tabs_to_close(entries, live).each do |key|
        cmux("close-surface", "--surface", state["prs"][key]["surface"], "--workspace", workspace, "--force")
      end
      entries.each do |e|
        gone = DONE_STATES.include?(e["state"]) && !live.include?(e["surface"])
        e.delete("surface") if CLOSE_TAB_STATES.include?(e["state"]) || gone
      end
    end

    def close_dismissed_tab(state, key)
      live = live_surfaces(state) or return
      surface = state["prs"][key]["surface"]
      workspace = state["workspace_ref"]
      cmux("close-surface", "--surface", surface, "--workspace", workspace, "--force") if live.include?(surface)
      locked { |fresh| fresh["prs"][key].delete("surface") if fresh["prs"].dig(key, "state") == "dismissed" }
    end

    def pane_exists?(workspace, pane)
      return false unless pane

      panes = cmux_json("list-panes", "--workspace", workspace)
      panes && panes["panes"].any? { |p| p["ref"] == pane }
    end

    def notify_arrivals(state, count)
      return if count.zero? || !cmux_available?(state)

      body = "#{count} PR#{"s" if count > 1} waiting to be started"
      cmux("notify", "--title", "Review desk", "--body", body, "--workspace", state["workspace_ref"])
    end

    def announce_verdict(entry)
      @verdicts_to_announce ||= []
      @verdicts_to_announce << entry
    end

    def set_status(state)
      announcements = @verdicts_to_announce || []
      @verdicts_to_announce = []
      return unless cmux_available?(state)

      workspace = state["workspace_ref"]
      announcements.each do |entry|
        body = "#{entry["repo"].split("/").last}##{entry["number"]}: #{verdict_label(entry) || "verdict ready"}"
        cmux("notify", "--title", "Review ready", "--body", body,
             "--workspace", workspace, "--surface", entry["surface"].to_s)
        cmux("trigger-flash", "--workspace", workspace, "--surface", entry["surface"].to_s)
      end
      counts = visible_entries(state, Time.now.utc).map { |e| e["state"] }.tally
      queued = counts.fetch("queued", 0) + counts.fetch("start-requested", 0)
      status = "#{counts.fetch("verdict-ready", 0)} ready · " \
               "#{counts.fetch("reviewing", 0)} reviewing · #{queued} queued"
      cmux("set-status", "reviews", status, "--workspace", workspace)
    end

    # --- Listener ---

    # Only watch loads gems; every other command runs from review tabs and stays stdlib-only.
    def load_falcon
      ENV["BUNDLE_GEMFILE"] ||= File.join(__dir__, "Gemfile")
      require "bundler/setup"
      require "falcon"
      require "async"
      require "async/http/endpoint"
    rescue Bundler::GemNotFound, Gem::LoadError => e
      abort "#{e.message}\nStart watch with #{WRAPPER_PATH}, which installs the listener's gems " \
            "(after a gem upgrade, run `bundle update json` in #{__dir__})."
    end

    # Binds before the first tick so a taken port aborts at once; CLOEXEC keeps the socket out of gh/cmux children.
    def open_listener(port)
      endpoint = Async::HTTP::Endpoint.parse("http://127.0.0.1:#{port}")
      [endpoint, endpoint.bound(close_on_exec: true)]
    rescue Errno::EADDRINUSE
      abort "Port #{port} is already in use. Stop the other watcher or pass --port; links must stay stable."
    end

    # Deferred work runs on the root task, so it outlives the request that queued it.
    def serve(endpoint, bound)
      Sync do |root|
        spawn = ->(job) { root.async { run_job(job) } }
        app = Falcon::Server.rack_middleware(rack_app(@token, spawn), cache: false)
        server = Falcon::Server.new(app, bound, protocol: endpoint.protocol, scheme: endpoint.scheme)
        server.singleton_class.prepend(QuietResets)
        server.run.wait
      end
    end

    # Browsers reset the idle connections they open speculatively; that isn't worth a stack trace per click.
    module QuietResets
      def accept(...)
        super
      rescue Errno::ECONNRESET, Errno::EPIPE
        nil
      end
    end

    # Slow routes answer at once and hand their work to `spawn`; the rest answer synchronously.
    def rack_app(token, spawn)
      lambda do |env|
        route = Http.route(Http.request_line(env), token)
        label = "http #{route.join(" ")}"
        ack = Http.ack(route)
        spawn.call(-> { timed(label) { respond(route) } }) if ack
        status, body = ack ? ["200 OK", html_page(*ack)] : timed(label) { respond(route) }
        [status.to_i, { "content-type" => "text/html; charset=utf-8" }, [body]]
      end
    end

    def run_job(job)
      job.call
    rescue StandardError => e
      warn "listener: #{e.class}: #{e.message}"
    end

    def respond(route)
      case route.first
      when :start then ["200 OK", html_page(*start_one(route.last))]
      when :dismiss then ["200 OK", html_page(dismiss(route.last), nil)]
      when :undismiss then ["200 OK", html_page(undismiss(route.last), nil)]
      when :start_all then ["200 OK", html_page(start_all, nil)]
      when :refresh then ["200 OK", html_page(refresh, nil)]
      when :bots then ["200 OK", html_page(show_bots(route.last), nil)]
      when :max_age then ["200 OK", html_page(show_max_age(route.last), nil)]
      when :forbidden then ["403 Forbidden", html_page("Missing or wrong token. Use the links in queue.md.", nil)]
      when :not_found then ["404 Not Found", html_page("Unknown path.", nil)]
      else ["400 Bad Request", html_page("Bad request.", nil)]
      end
    end

    def refresh
      tick ? "Refreshed — dashboard updated." : "GitHub fetch failed; the dashboard kept its last data."
    end

    def show_bots(show)
      rerender_with_filters("show_bots" => show)
      "Bot PRs #{show ? "shown" : "hidden"} — dashboard updated."
    end

    def show_max_age(days)
      rerender_with_filters("max_age_days" => days)
      "#{days ? "Hiding PRs created more than #{days}d ago" : "Showing PRs of all ages"} — dashboard updated."
    end

    # Hidden PRs stay tracked, so a filter click only re-renders cached state instead of fetching GitHub.
    def rerender_with_filters(changes)
      update_filters(changes)
      locked { |state| rerender(state) }
    end

    def rerender(state)
      @filters = filters
      render(state, Time.now.utc)
      set_status(state)
    end

    def start_outcome(entry)
      entry["state"] == "reviewing" ? "review tab opened" : "waiting for a free slot"
    end

    # shadcn's dark zinc tokens, inlined so the page renders instantly and makes no outside requests.
    PAGE_STYLE = <<~CSS
      :root { color-scheme: dark; --bg: #09090b; --fg: #fafafa; --muted: #a1a1aa; --border: #27272a;
              --card: #0c0c0f; --primary: #fafafa; --primary-fg: #18181b; }
      * { box-sizing: border-box; }
      body { margin: 0; min-height: 100vh; display: grid; place-items: center; padding: 16px; background: var(--bg);
             color: var(--fg); font: 14px/1.5 ui-sans-serif, system-ui, -apple-system, "Segoe UI", sans-serif;
             -webkit-font-smoothing: antialiased; }
      main { width: 100%; max-width: 28rem; }
      header { display: flex; align-items: center; gap: 10px; margin-bottom: 16px; }
      .mark { width: 28px; height: 28px; border-radius: 6px; background: var(--primary); color: var(--primary-fg);
              display: grid; place-items: center; font-weight: 700; font-size: 13px; }
      h1 { margin: 0; font-size: 16px; font-weight: 600; letter-spacing: -0.01em; }
      header p { margin: 0; color: var(--muted); font-size: 12px; }
      .card { border: 1px solid var(--border); border-radius: 12px; background: var(--card); padding: 24px;
              box-shadow: 0 1px 2px rgb(0 0 0 / 0.4); }
      .card p { margin: 0; }
      .button { display: inline-flex; align-items: center; height: 36px; padding: 0 16px; margin-top: 20px;
                border-radius: 8px; background: var(--primary); color: var(--primary-fg); font-weight: 500;
                text-decoration: none; transition: opacity 0.15s; }
      .button:hover { opacity: 0.9; }
      .button:focus-visible { outline: 2px solid var(--muted); outline-offset: 2px; }
    CSS

    def html_page(message, url)
      link = url ? %(<a class="button" href="#{ERB::Util.html_escape(url)}">Open the PR</a>) : ""
      # The empty icon stops the browser's tokenless /favicon.ico fetch, which would log a 403 on every click.
      <<~HTML
        <!doctype html><html lang="en"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1"><meta name="referrer" content="no-referrer">
        <title>Review Desk</title><link rel="icon" href="data:,"><style>#{PAGE_STYLE}</style></head>
        <body><main><header><div class="mark">R</div><div><h1>Review Desk</h1><p>Local review queue</p></div></header>
        <div class="card"><p>#{ERB::Util.html_escape(message)}</p>#{link}</div></main></body></html>
      HTML
    end

    def listener(state)
      info = state["listener"]
      return unless info && info["pid"]

      Process.kill(0, info["pid"])
      info
    rescue Errno::ESRCH, Errno::EPERM
      nil
    end

    def start_url(info, path)
      Http.url(info, path)
    end

    # --- Dashboard ---

    def render(state, now)
      entries = visible_entries(state, now)
      groups = [
        ["Verdict ready", "verdict-ready", :verdict],
        ["Reviewing", "reviewing", :verdict],
        ["Starting", "start-requested", :start],
        ["Queued", "queued", :start],
        ["No checkout", "no-checkout", :none],
      ]
      @listener_info = listener(state)
      updated = now.getlocal.strftime("%a %b %-d %H:%M")
      start_all = " · [start all](#{start_url(@listener_info, "/start-all")})" if @listener_info
      lines = ["# Review desk", "", "_Updated #{updated}_ · #{summary_line(entries)}#{start_all}", "",
               Dashboard.filter_line(state["prs"].values, @filters || filters, now, @listener_info), "",
               *legend_lines, ""]
      groups.each do |title, group_state, extra|
        rows = sort_rows(entries.select { |e| e["state"] == group_state })
        lines.concat(render_table(title, rows, extra, now))
      end
      recent = recent_rows(entries, now)
      lines.concat(render_table("Recently filed, taken, dropped, or dismissed", recent, :outcome, now))
      unless @listener_info
        lines << "Start one: `#{WRAPPER_PATH} start <repo>#<n>` · all queued: `... start --all`"
      end
      atomic_write(QUEUE_PATH, lines.join("\n") + "\n")
    end

    def visible_entries(state, now)
      state["prs"].values.select { |e| Transition.visible?(e, @filters || filters, now) }
    end

    def legend_lines
      LEGEND.values.map { |label, meaning| "- **#{label}** — #{meaning}" }
    end

    def summary_line(entries)
      queued = entries.select { |e| %w[queued start-requested].include?(e["state"]) }
      teams = queued.flat_map { |e| e["direct"] ? [] : e["teams"] }.tally.sort_by { |t, n| [-n, t] }
      team_text = teams.map { |t, n| "#{t} #{n}" }.join(", ")
      "**#{queued.size} queued** (#{queued.count { |e| e["direct"] }} direct#{", #{team_text}" unless teams.empty?})"
    end

    def recent_rows(entries, now)
      entries.select { |e| DONE_STATES.include?(e["state"]) && recent?(e, now) }
             .sort_by { |e| e["state_changed_at"] }.reverse
    end

    def sort_rows(rows)
      rows.sort_by { |e| e["created_at"].to_s }.reverse
    end

    def render_table(title, rows, extra, now)
      return [] if rows.empty?

      header = { verdict: "Verdict", start: "Start", outcome: "Outcome", none: "Checkout" }.fetch(extra)
      lines = ["## #{title} (#{rows.size})", "", "| PR | Title | Author | Base | Requested | Age | #{header} |",
               "|----|-------|--------|------|-----------|-----|------|"]
      rows.each do |e|
        cells = [
          "[#{short_ref(e)}](#{e["url"]})", cell(truncate(e["title"].to_s, 70)), e["author"].to_s,
          base_cell(e), request_cell(e), age(e["created_at"], now), extra_cell(e, extra),
        ]
        lines << "| #{cells.join(" | ")} |"
      end
      lines << ""
    end

    def extra_cell(entry, extra)
      case extra
      when :verdict then "#{verdict_cell(entry)}#{dismiss_link(entry) if entry["state"] == "verdict-ready"}"
      when :start
        stale = " · [stale verdict](file://#{entry["stale_verdict"]})" if entry["stale_verdict"]
        "#{start_cell(entry)}#{stale}#{dismiss_link(entry)}"
      when :outcome then outcome_cell(entry)
      when :none then "no `#{checkout_dir(entry["repo"]).sub(Dir.home, "~")}`#{dismiss_link(entry)}"
      end
    end

    def dismiss_link(entry)
      " · [dismiss](#{action_url(entry, "dismiss")})" if @listener_info
    end

    def action_url(entry, action)
      start_url(@listener_info, "/#{action}/#{entry["repo"]}/#{entry["number"]}")
    end

    def start_cell(entry)
      return "waiting for a slot" if entry["state"] == "start-requested"

      note = " · last try failed (#{cell(entry["last_error"])})" if entry["last_error"]
      note = " · follow-up#{note}" if entry["followup_at"]
      return "`review-desk.sh start #{short_ref(entry)}`#{note}" unless @listener_info

      "[start](#{start_url(@listener_info, "/start/#{entry["repo"]}/#{entry["number"]}")})#{note}"
    end

    def verdict_cell(entry)
      parts = []
      path = verdict_path(entry)
      parts << "[#{verdict_label(entry) || "verdict"}](file://#{path})" if File.exist?(path)
      artifact = verdict_artifact(entry)
      parts << "[explainer](#{artifact})" if artifact
      parts << "[stale](file://#{entry["stale_verdict"]})" if entry["stale_verdict"]
      parts.empty? ? "—" : parts.join(" · ")
    end

    def outcome_cell(entry)
      case entry["state"]
      when "taken" then "taken by #{entry["taken_by"]}"
      when "filed"
        artifact = verdict_artifact(entry)
        artifact ? "filed · [explainer](#{artifact})" : "filed"
      when "dismissed" then @listener_info ? "dismissed · [undo](#{action_url(entry, "undismiss")})" : "dismissed"
      else "dropped"
      end
    end

    def request_cell(entry)
      parts = []
      parts << "**direct**" if entry["direct"]
      parts.concat(entry["teams"].to_a)
      return parts.join(", ") if parts.any?

      entry["manual"] ? "you (manual)" : "?"
    end

    def base_cell(entry)
      base = entry["base"].to_s
      base == entry["default_branch"] ? "`#{base}`" : "**`#{base}`** (stacked)"
    end

    def short_ref(entry)
      "#{entry["repo"].split("/").last}##{entry["number"]}"
    end

    def cell(text)
      text.gsub("|", "\\|")
    end

    def truncate(str, max)
      str.length > max ? "#{str[0...max]}…" : str
    end

    def age(timestamp, now)
      return "?" unless timestamp

      seconds = now - Time.parse(timestamp)
      if seconds < 3600 then "#{(seconds / 60).to_i}m"
      elsif seconds < 86_400 then "#{(seconds / 3600).to_i}h"
      elsif seconds < 14 * 86_400 then "#{(seconds / 86_400).to_i}d"
      else "#{(seconds / (7 * 86_400)).to_i}w"
      end
    end

    def recent?(entry, now)
      entry["state_changed_at"] && now - Time.parse(entry["state_changed_at"]) < RETENTION_SECONDS
    end

    # --- Persistence ---

    def checkout_dir(repo)
      File.join(CHECKOUT_ROOT, repo.split("/").last)
    end

    # Watch and start both rewrite state.json, so serialize them on a lock file.
    # The mutex serializes the watch loop and listener thread; flock covers other processes.
    def locked
      FileUtils.mkdir_p(STATE_DIR)
      @lock_mutex.synchronize do
        File.open(LOCK_PATH, File::RDWR | File::CREAT) do |lock|
          lock.flock(File::LOCK_EX)
          state = load_state
          state["workspace_ref"] = @workspace_override if @workspace_override
          result = yield state
          save_state(state) unless dry_run
          result
        end
      end
    end

    def load_state
      return { "prs" => {} } unless File.exist?(STATE_PATH)

      JSON.parse(File.read(STATE_PATH)).tap { |s| s["prs"] ||= {} }
    end

    def filters
      DEFAULT_FILTERS.merge(load_config.slice(*DEFAULT_FILTERS.keys))
    end

    def load_config
      File.exist?(CONFIG_PATH) ? JSON.parse(File.read(CONFIG_PATH)) : {}
    rescue JSON::ParserError
      warn "Ignoring unreadable #{CONFIG_PATH}."
      {}
    end

    def update_filters(changes)
      return if dry_run

      atomic_write(CONFIG_PATH, JSON.pretty_generate(load_config.merge(changes)) + "\n")
    end

    def save_state(state)
      atomic_write(STATE_PATH, JSON.pretty_generate(state) + "\n")
    end

    def atomic_write(path, content)
      FileUtils.mkdir_p(File.dirname(path))
      tmp = "#{path}.tmp-#{Process.pid}"
      File.write(tmp, content)
      File.rename(tmp, path)
    end

    def sh_quote(str)
      # Block form: in a replacement string, \' means "text after the match".
      "'#{str.gsub("'") { %q('\\'') }}'"
    end
  end
end

if __FILE__ == $PROGRAM_NAME
  options = { interval: 300, max_concurrent: 3, teams: [], username: "rwc9u" }
  parser = OptionParser.new do |opts|
    opts.banner = "Usage: #{$PROGRAM_NAME} <watch|tick|start|dismiss|undismiss|prepare|prune|bots|max-age> [options]"
    opts.on("--interval SECONDS", Integer, "Seconds between watch ticks (default: 300)") do |v|
      options[:interval] = v
    end
    opts.on("--max-concurrent N", Integer, "Review sessions running at once (default: 3)") do |v|
      options[:max_concurrent] = v
    end
    opts.on("--team SLUG", "Only count requests from this team (repeatable; default: all)") do |v|
      options[:teams] << v
    end
    opts.on("--workspace REF", "cmux workspace for review tabs (default: recorded by watch)") do |v|
      options[:workspace] = v
    end
    opts.on("--port PORT", Integer, "watch: local port for dashboard start links (default: 47321)") do |v|
      options[:port] = v
    end
    opts.on("--username USERNAME", "GitHub username (default: rwc9u)") { |v| options[:username] = v }
    opts.on("--dry-run", "Fetch and render only: no spawning, no cmux, state.json untouched") do
      options[:dry_run] = true
    end
    opts.on("--all", "start: every queued PR") { options[:all] = true }
    opts.on("--again", "start: reopen a PR you already reviewed as a follow-up") { options[:again] = true }
    opts.on("--yes", "prune: actually remove the worktrees") { options[:yes] = true }
    opts.on("-h", "--help", "Show this help") do
      puts opts
      exit
    end
  end
  parser.parse!
  command = ARGV.shift

  desk = ReviewDesk::Desk.new(
    username: options[:username],
    max_concurrent: options[:max_concurrent],
    teams_filter: options[:teams],
    dry_run: options[:dry_run] || false,
    workspace: options[:workspace],
  )

  case command
  when "watch" then desk.watch(options[:interval], port: options[:port] || ReviewDesk::DEFAULT_PORT)
  when "tick" then desk.tick
  when "start"
    abort "start needs a PR reference, a PR URL, or --all" if ARGV.empty? && !options[:all]
    desk.start(ARGV, all: options[:all] || false, again: options[:again] || false)
  when "adopt"
    abort "adopt needs a PR URL or owner/repo#n" if ARGV.empty?
    puts desk.adopt(ARGV.first)
  when "dismiss", "undismiss"
    abort "#{command} needs a PR reference or a PR URL" if ARGV.empty?
    ARGV.each { |target| puts desk.public_send(command, target) }
  when "prepare"
    abort "prepare needs an owner/repo#n key" if ARGV.empty?
    exit(desk.prepare(ARGV.first) ? 0 : 1)
  when "prune" then desk.prune(yes: options[:yes] || false)
  when "bots" then desk.bots(ARGV.first)
  when "max-age"
    begin
      desk.max_age(ARGV.first)
    rescue ArgumentError => e
      abort e.message
    end
  else
    abort parser.banner
  end
end
