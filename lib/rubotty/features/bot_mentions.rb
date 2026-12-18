# frozen_string_literal: true

module Rubotty
  module Features
    class BotMentions < Base
      def self.feature_name = "bot_mentions"
      def self.description = "DMs community operators when a member directly mentions the bot in a room."
      def self.observes = %i[chat edit]
      def self.default_enabled? = false
      def self.failure_policy = :continue

      def initialize(adapters:, notifier:, storage: nil)
        @adapters = adapters
        @notifier = notifier
        @storage = storage
      end

      def call(context)
        message = context.message
        return context.continue unless @notifier && context.community
        return context.continue if message.author.bot? || message.author.system? || message.synthetic?

        adapter = @adapters[[message.origin.adapter_name, message.origin.account]]
        return context.continue unless adapter && mentioned?(message, adapter, message.origin.adapter_name)
        if @storage && message.ref
          claimed = @storage.claim_relay(source: message.ref, operation: "bot_mention",
                                         community: context.community.id, expires_at: Time.now + 86_400)
          return context.continue unless claimed
        end

        link = adapter.message_permalink(message.origin, message.ref.native_id) if message.ref
        author = message.author
        name = author.username ? "@#{author.username}" : author.any_name
        text = "#{name} mentioned me in #{context.community.name} / #{message.origin.label}.\n\n" \
               "#{message.body.truncate(700).text}"
        text = "#{text}\n\n#{link}" if link
        @notifier.notify_operators!(community_id: context.community.id, text: text, dm_only: true)
        context.continue
      end

      private

      def mentioned?(message, adapter, platform)
        body = message.body
        ids = [adapter.own_account_id, *adapter.own_account_ids].map(&:to_s).reject(&:empty?).uniq
        username = platform == :telegram ? adapter.own_username : nil
        if platform == :matrix && message.raw.is_a?(Hash)
          content = message.raw["content"] || {}
          content = content["m.new_content"] || content
          return true if (Array(content.dig("m.mentions", "user_ids")) & ids).any?
        end
        native_mention = body.spans.any? do |span|
          next false unless span.kind == :mention

          attrs = span.attributes
          next false if attrs[:mention_type].to_s == "role"

          id = attrs[:tg_user_id] || attrs[:discord_id] || attrs[:matrix_id] ||
               attrs[:"#{platform}_id_for_target"] || attrs[:user_id]
          if id
            ids.include?(id.to_s)
          else
            !username.to_s.empty? && username.casecmp?(attrs[:username].to_s)
          end
        end
        return true if native_mention

        # Text-only protocols have no mention entity. Match an exact @nickname,
        # without treating an e-mail address, URL, or a longer handle as a ping.
        return false unless %i[irc xmpp matrix api api_wrapper guest].include?(platform)

        ids = ids.map { |id| id.delete_prefix("occupant:") } if platform == :xmpp
        ids = ids.map { |id| id.delete_prefix("@") } if platform == :matrix
        ids << "rubotty" if %i[api api_wrapper guest].include?(platform)
        ids.any? do |id|
          body.text.match?(/(?<![\w@\/.])@#{Regexp.escape(id)}(?![\w@-]|\.\w)/i)
        end
      end
    end
  end
end
