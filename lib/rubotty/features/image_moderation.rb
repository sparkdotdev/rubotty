# frozen_string_literal: true

require "uri"

module Rubotty
  module Features
    class ImageModeration < Base
      def self.feature_name = "image_moderation"

      def self.description = "Removes uploaded photos and image files until a moderator approves them."

      def self.retention_notice
        "Keeps pending image copies, captions and sender details for up to 48 hours."
      end

      def self.observes = %i[chat edit]

      def self.default_enabled? = false

      IMAGE_EXTENSION = /\.(?:avif|bmp|gif|heic|heif|jpe?g|png|tiff?|webp)$/i

      def initialize(service:)
        @service = service
      end

      def call(context)
        message = context.message
        return context.continue unless @service && context.community
        return context.continue if message.author.bot? || message.author.system? || message.synthetic?
        unless message.attachments.any? { |file| image?(file) }
          linked = linked_image(message)
          return context.continue if linked.nil?

          context = Context.new(message: message.with(body: Core::RichText.new, attachments: [linked]),
                                community: context.community, channel: context.channel, config: context.config)
        end

        @service.hold(context)
        context.halt
      end

      private

      def image?(file)
        file.kind == :photo ||
          (file.kind == :document &&
            (file.mime_type.to_s.downcase.start_with?("image/") || IMAGE_EXTENSION.match?(file.filename.to_s)))
      end

      # On text-only transports an uploaded file is represented by its URL.
      # Recognise a direct image URL posted on its own, without treating links
      # embedded in ordinary conversation as uploads.
      def linked_image(message)
        return nil unless %i[irc xmpp].include?(message.origin.adapter_name) && message.attachments.empty?

        uri = URI.parse(message.body.text.strip)
        return nil unless uri.is_a?(URI::HTTPS) && IMAGE_EXTENSION.match?(uri.path.to_s)

        Core::Attachment.new(kind: :photo, url: uri.to_s, filename: File.basename(uri.path))
      rescue URI::InvalidURIError
        nil
      end
    end
  end
end
