# encoding: UTF-8

require 'cgi'
require 'uri'

module PageRequisites
  # regex to find links in href, src, data-src, data-url, url(), and srcset
  ASSET_REGEX = /(?:\b(href|src|data-src|data-url)\s*=\s*["']([^"']+)["'])|url\(\s*["']?([^"'\)]+)["']?\s*\)|\bsrcset\s*=\s*["']([^"']+)["']/i

  PAGE_EXTENSIONS = %w[
    .html .htm .shtml .shtm .xhtml
    .asp .aspx .asa .ashx .asmx
    .php .php3 .php4 .php5 .phtml
    .jsp .jspx .do .action
    .cgi .pl .cfm .dll
  ].freeze

  ASSET_LINK_RELS = %w[
    stylesheet icon preload modulepreload apple-touch-icon mask-icon
  ].freeze

  FRAME_TAGS = %w[iframe frame].freeze

  def self.extract(html_content)
    assets = []

    html_content.scan(ASSET_REGEX) do |match|
      attribute, attr_url, css_url, srcset_url = match
      url = attr_url || css_url || srcset_url
      next unless url
      url = CGI.unescapeHTML(url).strip

      if attribute
        attr = attribute.downcase
        match_pos = Regexp.last_match.begin(0)
        tag_snippet = enclosing_tag_snippet(html_content, match_pos)
        tag_name = tag_snippet && tag_snippet[/\A<\s*([a-zA-Z0-9:-]+)/, 1]&.downcase

        if attr == 'href'
          # keep <link rel="stylesheet|icon|..."> even when extensionless,
          # but skip navigation links when they look like HTML/server-rendered pages
          if page_url?(url)
            next unless tag_name == 'link' && asset_link_tag?(tag_snippet)
          end
        elsif attr == 'src'
          # don't crawl nested HTML pages inside <iframe> / <frame>
          next if FRAME_TAGS.include?(tag_name) && page_url?(url)
        end
      end

      # handle srcset (e.g. comma separated values like "image.jpg 1x, image2.jpg 2w")
      if srcset_url
        url.split(',').each do |src_def|
          src_url = src_def.strip.split(/\s+/).first
          assets << src_url if valid_asset?(src_url)
        end
      else
        assets << url if valid_asset?(url)
      end
    end

    assets.uniq
  end

  def self.enclosing_tag_snippet(html_content, match_pos)
    tag_start = html_content.rindex('<', match_pos)
    return nil unless tag_start
    # if there's a '>' between '<' and our match, we aren't inside an opening tag
    return nil if html_content[tag_start...match_pos].include?('>')

    tag_end = html_content.index('>', match_pos)
    tag_end ? html_content[tag_start..tag_end] : nil
  end

  def self.asset_link_tag?(tag_snippet)
    return false unless tag_snippet
    rel_match = tag_snippet.match(/\brel\s*=\s*(?:["']([^"']+)["']|([^\s>]+))/i)
    return false unless rel_match

    rel_tokens = (rel_match[1] || rel_match[2]).to_s.downcase.split(/\s+/)
    rel_tokens.any? { |token| ASSET_LINK_RELS.include?(token) }
  end

  def self.page_url?(url)
    path = begin
      URI.parse(url).path
    rescue URI::Error
      url.to_s.split(/[?#]/, 2).first
    end

    ext = File.extname(path.to_s).downcase
    ext.empty? || PAGE_EXTENSIONS.include?(ext)
  end

  def self.valid_asset?(url)
    url = url.to_s.strip
    return false if url.empty?
    return false if url.match?(/\A(?:data|mailto|javascript|tel|about|blob):/i) || url.start_with?('#')
    true
  end
end