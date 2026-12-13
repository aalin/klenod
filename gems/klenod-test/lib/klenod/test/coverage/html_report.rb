# frozen_string_literal: true

require "cgi/escape"
require "fileutils"

require_relative "summary"

module Klenod
  module Test
    module CoverageReports
      # Writes one HTML file without scripts or external resources.
      class HtmlReport
        DEFAULT_PATH = "coverage/index.html"

        def initialize(path: DEFAULT_PATH, time: Time.now)
          @path = path
          @time = time
        end

        def call(result, output)
          summary = Summary.from(result)
          FileUtils.mkdir_p(File.dirname(path))
          File.write(path, render(summary))

          output.puts
          output.puts "#{summary.percent}% covered (#{summary.executed_count}/#{summary.executable_count} lines)"
          output.puts "Wrote #{File.expand_path(path)}"
        end

        private

        attr_reader :path, :time

        def render(summary)
          incomplete = summary.incomplete_files.sort_by { [-it.missed_count, it.path] }

          <<~HTML
            <!DOCTYPE html>
            <html lang="en">
            <head>
            <meta charset="utf-8">
            <meta name="viewport" content="width=device-width, initial-scale=1">
            <meta name="color-scheme" content="light dark">
            <title>#{summary.percent}% covered – Coverage report</title>
            <style>
            #{STYLES}</style>
            </head>
            <body>
            <header class="#{summary.level}">
            <h1>Coverage report</h1>
            <p class="total"><strong>#{summary.percent}%</strong> of lines covered</p>
            #{bar(summary)}
            <dl>
            #{fact("Lines covered", "#{summary.executed_count} / #{summary.executable_count}")}
            #{fact("Files with uncovered lines", incomplete.length)}
            #{fact("Files fully covered", summary.complete_files.length)}
            #{fact("Files not loaded", summary.unloaded_paths.length)}
            #{fact("Created", time.strftime("%Y-%m-%d %H:%M"))}
            </dl>
            </header>
            <main>
            #{incomplete_section(incomplete)}
            #{unloaded_section(summary.unloaded_paths)}
            #{complete_section(summary.complete_files)}
            </main>
            </body>
            </html>
          HTML
        end

        def fact(label, value)
          "<div><dt>#{label}</dt><dd>#{value}</dd></div>"
        end

        def incomplete_section(files)
          return "<p>Every loaded line is covered.</p>" if files.empty?

          <<~HTML
            <section>
            <h2>Uncovered lines</h2>
            <p>The files with the most uncovered lines come first. Open a file to see its source.</p>
            #{file_list(files, "file")}
            </section>
          HTML
        end

        def unloaded_section(paths)
          return "" if paths.empty?

          groups = paths.group_by { File.dirname(it) }.sort.map do |directory, files|
            names = files.map { "<li>#{h(File.basename(it))}</li>" }.join
            "<tr><th scope=\"row\">#{h(directory)}</th><td><ul>#{names}</ul></td></tr>"
          end

          <<~HTML
            <section>
            <details class="group">
            <summary><h2>Not loaded by any test</h2> <span>#{CoverageReports.count(paths.length, "file")}</span></summary>
            <p>These files are not part of the total, because their executable lines are unknown.</p>
            <table class="unloaded">
            <thead><tr><th scope="col">Directory</th><th scope="col">Files</th></tr></thead>
            <tbody>#{groups.join("\n")}</tbody>
            </table>
            </details>
            </section>
          HTML
        end

        def complete_section(files)
          return "" if files.empty?

          <<~HTML
            <section>
            <details class="group">
            <summary><h2>Fully covered</h2> <span>#{CoverageReports.count(files.length, "file")}</span></summary>
            #{file_list(files, "complete")}
            </details>
            </section>
          HTML
        end

        def file_list(files, prefix)
          rows = files.each_with_index.map { |file, index| file_details(file, "#{prefix}-#{index + 1}") }
          "<div class=\"files\">#{rows.join("\n")}</div>"
        end

        def file_details(file, id)
          directory = (file.directory == ".") ? "" : "<span class=\"directory\">#{h(file.directory)}/</span>"
          links = file.uncovered_ranges.map do |range|
            "<a href=\"##{id}-L#{range.first}\">#{CoverageReports.format_range(range)}</a>"
          end
          missed = file.complete? ? "" : "#{file.missed_count} uncovered"

          <<~HTML
            <details class="file #{file.level}" id="#{id}">
            <summary>
            <span class="path">#{directory}#{h(file.name)}</span>
            <span class="missed">#{missed}</span>
            <span class="lines">#{file.executed_count}/#{file.executable_count}</span>
            #{bar(file)}
            <span class="percent">#{file.percent}%</span>
            </summary>
            #{"<nav aria-label=\"Uncovered lines\">Uncovered lines: #{links.join(" ")}</nav>" unless links.empty?}
            <div class="source" tabindex="0" role="region" aria-label="Source of #{h(file.path)}">
            <table>
            <thead><tr><th scope="col">Line</th><th scope="col">Hits</th><th scope="col">Source</th></tr></thead>
            <tbody>#{source_rows(file, id)}</tbody>
            </table>
            </div>
            </details>
          HTML
        end

        def source_rows(file, id)
          file.coverage.read(&:read).lines(chomp: true).each_with_index.map do |source, index|
            line = index + 1
            hits = file.coverage.counts[line]
            state = if hits
              hits.zero? ? " class=\"uncovered\"" : " class=\"covered\""
            end

            "<tr id=\"#{id}-L#{line}\"#{state}><th scope=\"row\">#{line}</th><td>#{hits}</td><td><code>#{h(source)}</code></td></tr>"
          end.join("\n")
        end

        def bar(item)
          "<span class=\"bar\" aria-hidden=\"true\"><span style=\"width: #{item.percent}%\"></span></span>"
        end

        def h(text) = CGI.escapeHTML(text)

        STYLES = <<~CSS
          :root {
            color-scheme: light dark;
            scrollbar-gutter: stable;
            --background: light-dark(#fafafa, #15171a);
            --surface: light-dark(#fff, #1d2024);
            --border: light-dark(#dfe2e6, #33373d);
            --text: light-dark(#1c1f23, #e6e8ea);
            --muted: light-dark(#5d646d, #9ba2ab);
            --link: light-dark(#0b57c2, #8ab8ff);
            --good: light-dark(#1a7f43, #4cc27a);
            --fair: light-dark(#8f5f00, #e0b040);
            --poor: light-dark(#c0303a, #ff7b7b);
            --covered-gutter: light-dark(#b9e6c8, #1f5c38);
            --covered-code: light-dark(#f0faf3, #1b2a22);
            --uncovered-gutter: light-dark(#f8b4b4, #8c2b32);
            --uncovered-code: light-dark(#ffecec, #3b2227);
            --mono: ui-monospace, "SF Mono", Menlo, Consolas, monospace;
          }
          * { box-sizing: border-box; }
          body {
            max-width: 72rem;
            margin: 0 auto;
            padding: 2.5rem 1.25rem 5rem;
            background: var(--background);
            color: var(--text);
            font: 0.9375rem/1.5 system-ui, sans-serif;
          }
          h1, h2, p, dl, dd, ul { margin: 0; padding: 0; }
          h1 { color: var(--muted); font-size: 1rem; font-weight: 500; }
          h2 { display: inline; font-size: 1.125rem; }
          a { color: var(--link); }
          :focus-visible { outline: 2px solid var(--link); outline-offset: 2px; }
          .good { --level: var(--good); }
          .fair { --level: var(--fair); }
          .poor { --level: var(--poor); }
          .total { margin-bottom: 0.75rem; font-size: 1.125rem; }
          .total strong { color: var(--level); font-size: 3rem; line-height: 1.2; letter-spacing: -0.03em; }
          .bar { display: block; height: 0.375rem; border-radius: 1rem; overflow: hidden; background: var(--border); }
          .bar span { display: block; height: 100%; background: var(--level); }
          header dl { display: flex; flex-wrap: wrap; gap: 1rem 2.5rem; margin-top: 1.25rem; }
          dt { color: var(--muted); font-size: 0.8125rem; }
          dd { font-weight: 600; font-variant-numeric: tabular-nums; }
          section { margin-top: 2.5rem; }
          section > p, .group > p { margin: 0.25rem 0 0.75rem; color: var(--muted); }
          summary { cursor: pointer; }
          .group > summary span { margin-left: 0.5rem; color: var(--muted); }
          .group[open] > summary { margin-bottom: 0.75rem; }
          .files { border: 1px solid var(--border); border-radius: 0.5rem; background: var(--surface); overflow: clip; }
          .file + .file { border-top: 1px solid var(--border); }
          .file > summary {
            display: grid;
            grid-template-columns: minmax(0, 1fr) 7rem 5rem 7rem 3.5rem;
            gap: 1rem;
            align-items: center;
            padding: 0.5rem 1rem;
            font-variant-numeric: tabular-nums;
          }
          .file > summary::-webkit-details-marker { display: none; }
          .file > summary:hover, .file[open] > summary { background: color-mix(in srgb, var(--text) 5%, var(--surface)); }
          .file > summary:focus-visible { outline-offset: -2px; }
          .path { overflow-wrap: anywhere; font: 0.8125rem/1.5 var(--mono); }
          .path::before { content: "▸"; display: inline-block; width: 1.25rem; color: var(--muted); }
          .file[open] .path::before { content: "▾"; }
          .directory, .lines, .missed { color: var(--muted); }
          .missed, .lines, .percent { font-size: 0.8125rem; text-align: right; }
          .percent { color: var(--level); font-weight: 600; }
          nav { display: flex; flex-wrap: wrap; gap: 0.25rem 0.75rem; padding: 0.625rem 1rem; border-top: 1px solid var(--border); font-size: 0.8125rem; }
          .source { overflow-x: auto; border-top: 1px solid var(--border); }
          .source table { width: 100%; border-collapse: collapse; font: 0.8125rem/1.6 var(--mono); }
          .source th, .source td { padding: 0 0.75rem; text-align: right; font-weight: 400; color: var(--muted); }
          .source thead th { font: 0.75rem/2 system-ui, sans-serif; }
          .source th:last-child, .source td:last-child { width: 100%; text-align: left; }
          .source code { font: inherit; white-space: pre; }
          .source tr { scroll-margin-top: 4rem; }
          .source :is(.covered, .uncovered) > * { background: var(--gutter); color: var(--text); }
          .source :is(.covered, .uncovered) > :last-child { background: var(--code); }
          .covered { --gutter: var(--covered-gutter); --code: var(--covered-code); }
          .uncovered { --gutter: var(--uncovered-gutter); --code: var(--uncovered-code); }
          .uncovered td:nth-child(2) { font-weight: 700; }
          .source tr:target { outline: 2px solid var(--link); outline-offset: -2px; }
          .unloaded { width: 100%; border-collapse: collapse; font: 0.8125rem/1.5 var(--mono); }
          .unloaded th, .unloaded td { padding: 0.375rem 1rem 0.375rem 0; border-top: 1px solid var(--border); text-align: left; vertical-align: top; font-weight: 400; overflow-wrap: anywhere; }
          .unloaded thead th { border: 0; color: var(--muted); font-family: system-ui, sans-serif; }
          .unloaded tbody th { width: 45%; color: var(--muted); }
          .unloaded ul { display: flex; flex-wrap: wrap; gap: 0 1.25rem; list-style: none; }
          @media (max-width: 44rem) {
            .file > summary { grid-template-columns: minmax(0, 1fr) 3.5rem; }
            .missed, .lines, .file .bar { display: none; }
          }
        CSS
        private_constant :STYLES
      end
    end
  end
end
