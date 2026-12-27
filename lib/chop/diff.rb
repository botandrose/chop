require "active_support/core_ext/string/inflections"
require "active_support/core_ext/object/blank"
require "active_support/core_ext/class/attribute"
require "active_support/hash_with_indifferent_access"
require "chop/config"
require "chop/regex_templates"

module Chop
  class Diff < Struct.new(:selector, :table, :session, :timeout, :block)
    def self.diff! selector, table, session: Capybara.current_session, timeout: Capybara.default_max_wait_time, atomic: Chop.atomic_diff, errors: [], **kwargs, &block
      errors += session.driver.invalid_element_errors
      errors += [Cucumber::MultilineArgument::DataTable::Different]
      session.document.synchronize timeout, errors: errors do
        instance = new(selector, table, session, timeout, block)
        instance.instance_variable_set(:@atomic, atomic)
        instance.diff! **kwargs
      end
    end

    def cell_to_image_filename cell
      cell.all("img", allow_reload: true).map do |img|
        File.basename(img[:src] || "").split("?")[0].sub(/-[0-9a-f]{64}/, '')
      end.first
    end

    class_attribute :default_selector, :rows_finder, :cells_finder, :text_finder

    self.rows_finder = -> { raise "Missing rows finder!" }
    self.cells_finder = -> { raise "Missing cells finder!" }
    self.text_finder = ->(cell) { cell.text }

    attr_accessor :header_transformations, :transformations

    attr_accessor :regex_templates_enabled, :regex_fields

    def initialize selector = nil, table = nil, session = Capybara.current_session, timeout = Capybara.default_max_wait_time, block = nil, &other_block
      super
      self.selector ||= default_selector
      self.header_transformations = []
      self.transformations = []
      instance_eval &block if block.respond_to?(:call)
      instance_eval &other_block if block_given?
    end

    def header_transformation &block
      header_transformations << block
    end

    def header index=nil, &block
      if index
        header_transformation do |row|
          if index.is_a?(Symbol)
            index = row.index do |cell|
              text_finder.call(cell).parameterize.underscore.to_sym == index
            end
          end
          row[index] = yield(row[index])
          row
        end
      else
        if block.arity.zero?
          @new_header_block = block
        else
          header_transformation do |row|
            yield(row)
          end
        end
      end
    end

    def transformation &block
      transformations << block
    end

    # Enable embedded-regex templates within cells.
    # Optionally restrict application to specific fields (by header name or 1-based index).
    def regex *fields
      self.regex_templates_enabled = true
      self.regex_fields = fields unless fields.empty?
    end

    def hash_transformation &block
      transformation do |rows|
        header = rows[0]
        keys = header.to_a.map.with_index do |cell, index|
          key = cell.text.parameterize.underscore
          next key if key.present?
          next cell.text if cell.text.present?
          index + 1
        end
        body = rows[1..-1]
        hashes = body.map { |row| HashWithIndifferentAccess[keys.zip(row)] }
        yield hashes
        [header] + hashes.map(&:values)
      end
    end

    def field key
      hash_transformation do |hashes|
        hashes.map! do |row|
          row.merge key => yield(row[key])
        end
      end
    end

    def image *keys
      keys.each do |key|
        field(key) do |cell|
          cell_to_image_filename(cell)
        end
      end
    end

    def rows &block
      self.rows_finder = block
    end

    def cells &block
      self.cells_finder = block
    end

    def text &block
      self.text_finder = block
    end

    def allow_not_found
      @allow_not_found = true
    end

    def discard_header_when_no_rows_found
      transformation do |rows|
        rows.one? ? [[]] : rows
      end
    end

    def to_a
      wait_for_idle! if @atomic
      freeze_page_scripts! if @atomic
      @new_header = @new_header_block.call if @new_header_block
      rows = rows_finder.call(root).map { |row| cells_finder.call(row).to_a }
      rows = normalize(rows)

      header = @new_header ? normalize([@new_header]).first : rows.shift || []
      header = header_transformations.reduce(header) do |header, transformation|
        header = transformation.call(header)
        normalize([header]).first
      end

      if header
        rows = [header] + rows
        rows = normalize(rows)
      end

      rows = transformations.reduce(rows) do |rows, transformation|
        rows = transformation.call(rows)
        normalize(rows)
      end

      rows.map do |row|
        row.map do |cell|
          text_finder.call(cell)
        end
      end
    ensure
      unfreeze_page_scripts! if @atomic
    end

    def diff! cucumber_table = table, **kwargs
      actual = to_a
      # FIXME should just delegate to Cucumber's #diff!. Cucumber needs to handle empty tables better.
      if !cucumber_table.raw.flatten.empty? && !actual.flatten.empty?
        if regex_templates_enabled
          cucumber_table = Chop::RegexTemplates.apply(cucumber_table, actual, regex_fields)
        end
        cucumber_table.diff! actual, **kwargs
      elsif cucumber_table.raw.flatten != actual.flatten
        raise Cucumber::MultilineArgument::DataTable::Different.new(cucumber_table)
      end
    end

    private

    def normalize rows
      max = rows.map(&:count).max
      rows.map do |row|
        row.to_a << "" while row.length < max
        row.map { |cell| Node(cell) }
      end
    end


    def root
      @root ||= begin
        if selector.is_a?(Capybara::Node::Element)
          selector
        else
          session.find(selector, wait: timeout)
        end
      rescue Capybara::ElementNotFound
        raise unless @allow_not_found
        Node("")
      end
    end

    def cdp_page
      session.driver.browser.page
    rescue NoMethodError
      nil
    end

    # The page has to look quiet for a continuous window before we believe it,
    # since the gap between a click and the fetch it triggers also looks quiet.
    # Widen this on slow or oversubscribed machines, where "quiet" more often
    # means "descheduled" than "finished".
    IDLE_POLL_INTERVAL = 0.05
    IDLE_SAMPLES_REQUIRED = 10

    # A `src` on a lazy or disabled frame is never fetched, so counting those as
    # pending means the page never goes idle and every atomic diff burns its
    # whole timeout. `busy` covers a lazy frame that has just come into view.
    PENDING_FRAMES_SELECTOR = 'turbo-frame[busy], turbo-frame[src]:not([complete]):not([disabled]):not([loading="lazy"])'

    def wait_for_idle!
      return unless cdp_page

      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      idle_samples = 0
      loop do
        break if Process.clock_gettime(Process::CLOCK_MONOTONIC) - start > timeout
        pending_frames = session.evaluate_script("document.querySelectorAll(#{PENDING_FRAMES_SELECTOR.inspect}).length")
        pending_network = session.driver.browser.network.pending_connections
        idle_samples = (pending_frames == 0 && pending_network == 0) ? idle_samples + 1 : 0
        break if idle_samples >= IDLE_SAMPLES_REQUIRED
        sleep IDLE_POLL_INTERVAL
      end
    end

    def freeze_page_scripts!
      page = cdp_page
      return unless page
      page.command("Emulation.setScriptExecutionDisabled", value: true)
    end

    def unfreeze_page_scripts!
      page = cdp_page
      return unless page
      page.command("Emulation.setScriptExecutionDisabled", value: false)
    end

    def Node value
      if value.respond_to?(:text)
        value
      else
        Capybara::Node::Simple.new(value.to_s)
      end
    end
  end
end
