module Ecommerce
  module Shopping
    # Dated delivery windows for an address. Dates start after the district's
    # Province#delivery_time_in_days (plus one day past the cutoff hour), and
    # each date gets the windows configured in the shopping_delivery_windows
    # Control ("09-13|9 am – 1 pm,14-18|2 – 6 pm"). Weekdays listed in
    # shopping_delivery_closed_weekdays (0 = Sunday, comma separated) are
    # skipped. There is no capacity limit in v1.
    class DeliveryOptions
      MAX_OPTIONS = 10 # a WhatsApp list holds 10 rows
      ZONE = ActiveSupport::TimeZone["Lima"]

      def self.call(**kwargs)
        new(**kwargs).call
      end

      def self.valid?(district:, date:, window:, now: Time.current)
        call(district: district, now: now).any? { |o| o[:date] == date.to_s && o[:window] == window.to_s }
      end

      # Readable label of a window key ("09-13" → "9 am – 1 pm"), or the key
      # itself when the Control no longer lists it.
      def self.window_label(key)
        return nil if key.blank?
        new(district: nil).send(:parse_windows).to_h[key.to_s] || key.to_s
      end

      def initialize(district:, now: Time.current, locale: I18n.locale)
        @district = district
        @now = now.in_time_zone(ZONE)
        @locale = locale
      end

      def call
        windows = parse_windows
        return [] if windows.empty?
        days_ahead = Ecommerce::Control.get_control_value("shopping_delivery_days_ahead").to_i
        days_ahead = 4 if days_ahead <= 0
        closed = Ecommerce::Control.get_control_value("shopping_delivery_closed_weekdays").to_s.split(",").map(&:strip).reject(&:blank?).map(&:to_i)

        date = first_date
        options = []
        guard = 0
        while options.size < MAX_OPTIONS && guard < days_ahead + 14
          guard += 1
          unless closed.include?(date.wday)
            windows.each { |key, label| options << option(date, key, label) }
            break if options.map { |o| o[:date] }.uniq.size >= days_ahead
          end
          date += 1
        end
        options.first(MAX_OPTIONS)
      end

      private

      def first_date
        province = Ecommerce::Province.find_for_district(@district)
        lead = [province&.delivery_time_in_days.to_i, 0].max
        cutoff = Ecommerce::Control.get_control_value("shopping_delivery_cutoff_hour")
        cutoff = cutoff.nil? ? 11 : cutoff.to_i
        lead += 1 if @now.hour >= cutoff
        @now.to_date + lead
      end

      def parse_windows
        raw = Ecommerce::Control.get_control_value("shopping_delivery_windows").to_s
        raw.split(",").filter_map do |entry|
          key, label = entry.split("|", 2).map { |s| s.to_s.strip }
          next if key.blank?
          [key, label.presence || key]
        end
      end

      def option(date, key, label)
        I18n.with_locale(@locale.to_s.start_with?("en") ? :"en-PE" : :"es-PE") do
          {
            id: "#{date.iso8601}:#{key}",
            date: date.iso8601,
            window: key,
            day_label: day_label(date),
            window_label: label,
            label: "#{day_label(date)} · #{label}"
          }
        end
      end

      def day_label(date)
        en = @locale.to_s.start_with?("en")
        days = en ? %w[Sun Mon Tue Wed Thu Fri Sat] : %w[Dom Lun Mar Mié Jue Vie Sáb]
        months = en ? %w[Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec] : %w[ene feb mar abr may jun jul ago sep oct nov dic]
        "#{days[date.wday]} #{date.day} #{months[date.month - 1]}"
      end
    end
  end
end
