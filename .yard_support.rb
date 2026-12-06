# frozen_string_literal: true

require 'kramdown'
require 'kramdown-parser-gfm'

# Custom markup provider class that always renders Kramdown using GFM (Github Flavored Markdown).
# GFM is needed to render markdown tables and fenced code blocks in the README.
class KramdownGfmDocument < Kramdown::Document
  def initialize(source, options = {})
    options[:input] = 'GFM' unless options.key?(:input)
    super
  end
end

# Insert the new provider as the highest priority option for Markdown.
# See:
# - https://github.com/lsegal/yard/issues/1157
# - https://github.com/lsegal/yard/issues/1017
# - https://github.com/lsegal/yard/blob/main/lib/yard/templates/helpers/markup_helper.rb
YARD::Templates::Helpers::MarkupHelper::MARKUP_PROVIDERS[:markdown].insert(
  0,
  { const: 'KramdownGfmDocument' }
)

require 'rbs'

# Copies the types in Sorbet's RBS signature comments into the YARD +@param+ and +@return+ tags.
# Types are written once, in the +#:+ comment, and both Sorbet and the docs use them:
#
#   # @param state Contextual information for the performer.
#   # @return Whether work was started.
#   #: (?Hash[Symbol, untyped]? state) -> bool?
#   def create_thread(state = nil)
#
# It logs a warning when a method has a signature and also has types in its YARD tags,
# or when a signature can't be parsed. The warning makes +bin/lint+ fail.
module YardRbsSignatures
  BASE_TYPES = { 'bool' => 'Boolean', 'untyped' => 'Object', 'top' => 'Object', 'instance' => 'self' }.freeze

  module_function

  def yard_types(type)
    case type
    when RBS::Types::Optional then [*yard_types(type.type), 'nil'].uniq
    when RBS::Types::Union then type.types.flat_map { |t| yard_types(t) }.uniq
    when RBS::Types::ClassInstance, RBS::Types::Interface, RBS::Types::Alias
      name = type.name.to_s.delete_prefix('::')
      args = type.args.map { |arg| yard_types(arg).join(', ') }
      [args.empty? ? name : "#{name}<#{args.join(', ')}>"]
    else
      [BASE_TYPES.fetch(type.to_s, type.to_s)]
    end
  end

  # Returns the +#:+ comment directly above the method, joined with any +#|+ lines that continue it.
  def signature(method)
    lines = File.readlines(method.file)
    index = method.line - 2
    parts = []
    while index >= 0 && (match = lines[index].match(/^\s*#([:|])\s?(.*)$/))
      parts.unshift(match[2])
      index -= 1
      break if match[1] == ':'
    end
    parts.join(' ') unless parts.empty?
  end

  def tag_for(method, tag_name, name = nil)
    method.tags(tag_name).find { |tag| tag.name == name } || begin
      method.docstring.add_tag(YARD::Tags::Tag.new(tag_name, '', nil, name))
      method.tags(tag_name).last
    end
  end

  # Removes the +#:+ and +#|+ lines from the documentation text, so that signatures don't appear in the docs.
  def strip_signatures(object)
    text = object.docstring.all
    return unless text.match?(/^[:|](\s|$)/)

    object.docstring = text.lines.grep_v(/^[:|](\s|$)/).join
  end

  # Checks the comment as it was written. YARD adds its own types to some tags,
  # for example +@return [Boolean]+ on methods that end in +?+, so the tags can't be used for this check.
  def written_types?(method)
    method.docstring.all.match?(/^@(?:param\s+(?:\w+\s+)?|return\s+)\[/)
  end

  def apply_types(tag, types, _method)
    tag.types = types
  end

  def apply(method)
    source = signature(method) or return
    log.warn "#{method.file}:#{method.line} #{method.path} has YARD types and an RBS signature; remove the YARD types" if written_types?(method)
    unless source.lstrip.start_with?('(', '->', '[', '{', '?{')
      # Attribute signature, e.g. `#: Integer` above `attr_reader :count`
      apply_types(tag_for(method, :return), yard_types(RBS::Parser.parse_type(source)), method)
      return
    end

    function = RBS::Parser.parse_method_type(source).type
    params = function.required_positionals + function.optional_positionals
    params.each { |param| apply_types(tag_for(method, :param, param.name.to_s), yard_types(param.type), method) if param.name }
    function.required_keywords.merge(function.optional_keywords).each do |name, param|
      apply_types(tag_for(method, :param, name.to_s), yard_types(param.type), method)
    end
    apply_types(tag_for(method, :return), yard_types(function.return_type), method)
  rescue RBS::ParsingError => e
    log.warn "#{method.file}:#{method.line} #{method.path} has an unparseable RBS signature: #{e.message}"
  end
end

YARD::Parser::SourceParser.after_parse_list do
  YARD::Registry.all.each do |object| # rubocop:disable Rails/FindEach
    YardRbsSignatures.strip_signatures(object)
    YardRbsSignatures.apply(object) if object.type == :method && object.file
  end
end
