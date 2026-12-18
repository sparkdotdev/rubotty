# frozen_string_literal: true

require "json"
require "securerandom"
require "uri"

module Rubotty
  module ControlPlane
    # A pending image is private to the review audience. Telegram file IDs
    # survive removal and can be reused by the same bot. Other platforms may
    # invalidate attachments when their original message disappears, so copy
    # them into the existing short-lived file store before removing the post.
    class ImageReviews
      TTL = 48 * 3600
      PRUNE_KIND = "image_reviews_prune"
      PRUNE_INTERVAL = 15 * 60
      COMMAND = %r{\A\s*/?(approve-image|reject-image)\s+([0-9a-f]{16})\s*\z}i
      Publication = Struct.new(:receipt, :complete, keyword_init: true)

      def initialize(db:, registry:, adapters:, notifier:, rehoster: nil, files: nil,
                     storage: nil, message_ttl: nil, audit: nil, logger: nil, clock: -> { Time.now })
        @rows = db[:image_reviews]
        @registry = registry
        @adapters = adapters
        @notifier = notifier
        @rehoster = rehoster
        @files = files
        @storage = storage
        @message_ttl = message_ttl
        @audit = audit
        @logger = logger
        @clock = clock
      end

      def hold(context)
        message = context.message
        source = message.origin
        adapter = adapter_for(source)
        return unless message.ref

        unless adapter&.capabilities_for(source)&.moderates?(:delete)
          tell_failure(context, "This adapter cannot remove member images.")
          return
        end

        row = reserve(context)
        return if row.nil? # Duplicate inbound delivery.

        native = native_telegram?(message)
        payload = retain(context) unless native
        original_removed = remove_original(adapter, message)
        copies_removed = remove_copies(context)
        unless original_removed && copies_removed
          close(row, "failed")
          expire_files(row[:community_id], payload)
          tell_failure(context, "The original image could not be removed. Please remove it manually.")
          return
        end

        payload ||= retain(context)
        if payload[:attachments].any? { |file| file[:url].nil? && !(native && file[:native_ref]) }
          close(row, "failed")
          expire_files(row[:community_id], payload)
          tell_failure(context, "The image was removed, but a review copy could not be retained.")
          return
        end

        @rows.where(id: row[:id], state: "removing").update(state: "pending", payload: JSON.generate(payload))
        record(context.community, source, message.ref, "held", message.author, nil)
        notify(context, row, payload, native)
      rescue StandardError => e
        @logger&.warn { "image reviews: could not hold #{message&.ref}: #{e.class}" }
        fail_preparing_review(row) if row
        tell_failure(context, "Image moderation encountered an error. Please check the original post.")
      end

      # The console supplies its freshly resolved operator memberships, so a
      # review code never grants standing in the community it belongs to.
      def answer(text:, memberships:, author:)
        match = COMMAND.match(text.to_s)
        return nil unless match

        row = @rows.where(code: match[2].downcase, community_id: memberships.map(&:id)).first
        return "That image review is unavailable." if row.nil? || row[:expires_at] <= @clock.call
        return "That image review has already been answered." unless row[:state] == "pending"

        snapshot = @registry.current
        community = snapshot.community_by_id(row[:community_id])
        channel = snapshot.channel_by_endpoint_key(row[:endpoint_id])
        return "The original room is unavailable." unless community&.active? && channel&.community_id == community.id

        source = channel.endpoint
        unless source.adapter_name.to_s == row[:adapter] && source.account == row[:account] &&
               channel.route_key.to_s == row[:route_key]
          return "The original connection has changed."
        end

        approve = match[1].casecmp?("approve-image")
        # Claim before any delivery. Two concurrent approvals cannot both repost.
        state = approve ? "publishing" : "rejected"
        now = @clock.call
        claimed = @rows.where(id: row[:id], state: "pending").where { expires_at > now }
                       .update(state: state)
        return "That image review has already been answered." if claimed.zero?

        payload = JSON.parse(row[:payload], symbolize_names: true)
        if approve
          publish(row, community, source, payload, author)
        else
          expire_files(community.id, payload)
          close(row, "rejected")
          record(community, source, original_ref(row), "rejected", author_from(payload), author)
          "Image refused and kept out of the room."
        end
      rescue StandardError => e
        @logger&.warn { "image reviews: decision failed: #{e.class}" }
        "The decision encountered an error. Check the room before trying again."
      end

      def prune
        now = @clock.call
        @rows.where { expires_at <= now }.delete
      end

      private

      def reserve(context)
        message = context.message
        row = {
          community_id: context.community.id, endpoint_id: message.origin.id,
          native_id: message.ref.native_id, adapter: message.origin.adapter_name.to_s,
          account: message.origin.account, route_key: context.channel.route_key.to_s,
          code: SecureRandom.hex(8), state: "removing", expires_at: @clock.call + TTL
        }
        row.merge(id: @rows.insert(row))
      rescue Sequel::UniqueConstraintViolation
        nil
      end

      def native_telegram?(message)
        message.origin.adapter_name == :telegram &&
          message.attachments.all? { |file| !file.native_ref.to_s.empty? }
      end

      def retain(context)
        message = context.message
        attachments = message.attachments.map do |file|
          link = @rehoster&.rehost(
            attachment: file, community_id: context.community.id,
            room_key: context.community.room_key_of(context.channel), retention_days: 2,
            max_bytes: Util::MediaFetcher::DEFAULT_LIMIT
          )
          file.to_h.merge(url: link, rehosted: !link.nil?,
                          native_ref: message.origin.adapter_name == :telegram ? file.native_ref : nil)
        end
        spans = message.body.spans.map do |span|
          { kind: span.kind, begin_index: span.begin_index, end_index: span.end_index, attributes: span.attributes }
        end
        { attachments: attachments, text: message.body.text, spans: spans,
          author: message.author.to_h.reject { |key, _| key == :avatar_url },
          hub_target_room_id: message.hub_target_room_id,
          hub_exclude_endpoint_ids: message.hub_exclude_endpoint_ids }
      end

      def remove_original(adapter, message)
        ids = message.raw.is_a?(Hash) ? Array(message.raw["rubotty_album_message_ids"]) : []
        ids = [message.ref.native_id] if ids.empty? || message.origin.adapter_name != :telegram
        results = ids.uniq.map do |id|
          ref = Core::MessageRef.new(message.origin.id, id)
          command = Core::Moderation::Command.new(action: :delete, issuer: "image moderation",
                                                  origin: message.origin, target_ref: ref)
          adapter.moderate(command, message.origin, id)
        end
        results.all?(&:ok?)
      end

      def remove_copies(context)
        return true unless @storage

        ref = context.message.ref
        copies = (@storage.counterparts(ref) + @storage.origins(ref)).uniq
        removed = copies.map do |copy|
          endpoint = context.community.topology.endpoint(copy.endpoint_id)
          adapter = endpoint && adapter_for(endpoint)
          next false unless adapter&.capabilities_for(endpoint)&.moderates?(:delete)

          command = Core::Moderation::Command.new(action: :delete, issuer: "image moderation",
                                                  origin: endpoint, target_ref: copy)
          adapter.moderate(command, endpoint, copy.native_id).ok?
        end
        @storage.forget(ref) if removed.all?
        removed.all?
      end

      def notify(context, row, payload, native)
        message = context.message
        links = payload[:attachments].filter_map { |file| file[:url] }
        name = user_label(message.author)
        text = "Image review in #{context.community.name} / #{message.origin.label}, uploaded by #{name}.\n" \
               "Approve with /approve-image #{row[:code]} or refuse with /reject-image #{row[:code]}.\n" \
               "This review expires after 48 hours."
        text = "#{text}\n\n#{links.join("\n")}" unless links.empty?
        text = "#{text}\nSome previews are only available through the Telegram bot." if native && links.size < payload[:attachments].size
        text = "#{text}\n\nCaption: #{payload[:text].slice(0, 400)}" unless payload[:text].to_s.empty?
        # Send native media with the instructions to Telegram operators when
        # possible. Other DM transports receive the same instructions and
        # short-lived review links.
        delivery = @notifier.notify_operators!(community_id: context.community.id, text: text, dm_only: true) do |candidate|
          native && notify_native(context, payload, text, candidate)
        end
        @logger&.warn { "image reviews: no operator reached for #{row[:code]}" } if delivery.none?
      end

      def notify_native(context, payload, instructions, candidate)
        return false unless candidate[:adapter].to_s == "telegram"

        source = context.message.origin
        adapter = adapter_for(source)
        endpoint = Core::Endpoint.new(id: "image-review-dm:#{source.account}:#{candidate[:native_id]}",
                                     adapter_name: :telegram, account: source.account,
                                     settings: { chat_id: candidate[:native_id] })
        attachments = files_from(payload, native: true)
        preview = Core::Message.new(kind: :system, ref: nil, origin: endpoint,
                                    body: instructions, attachments: attachments)
        receipt = adapter.deliver(preview, endpoint)
        !receipt.nil? && Array(receipt.extra[:notes]).empty?
      rescue StandardError => e
        @logger&.warn { "image reviews: could not DM a native preview: #{e.class}" }
        false
      end

      def tell_failure(context, detail)
        message = context.message
        adapter = adapter_for(message.origin)
        link = adapter&.message_permalink(message.origin, message.ref.native_id) if message.ref
        text = "Image moderation in #{context.community.name} / #{message.origin.label}. #{detail}\n" \
               "Posted by #{user_label(message.author)} (message #{message.ref&.native_id})."
        text = "#{text}\n#{link}" if link
        @notifier.notify_operators!(community_id: context.community.id, text: text, dm_only: true)
      rescue StandardError => e
        @logger&.warn { "image reviews: could not send failure alert: #{e.class}" }
      end

      def publish(row, community, source, payload, operator)
        publication = post(source, source, payload)
        if publication.nil?
          close(row, "failed")
          return "The image could not be reposted. Please ask the member to upload it again."
        end

        # The bot's repost does not re-enter the inbound pipeline. Publish to
        # the other enabled bridge destinations explicitly and link their refs.
        incomplete = !publication.complete
        if community.feature_enabled?(source.id, "bridge")
          bridge_targets(community, source, payload).each do |room, target|
            copy = post(target, source, payload)
            next if copy.nil?

            incomplete ||= !copy.complete
            @storage&.record(source: publication.receipt.ref, destination: copy.receipt.ref, room_id: room.id,
                             expires_at: @message_ttl && @clock.call + @message_ttl)
          rescue StandardError => e
            incomplete = true
            @logger&.warn { "image reviews: could not relay an approved image to #{target.id}: #{e.class}" }
          end
        end
        close(row, "approved")
        record(community, source, original_ref(row), "approved", author_from(payload), operator)
        return "Image approved, but some media or attribution deliveries were incomplete. Please check the room." if incomplete

        "Image approved and reposted in the original room."
      rescue StandardError => e
        close(row, "failed")
        @logger&.warn { "image reviews: could not finish publishing #{row[:code]}: #{e.class}" }
        "The image could not be fully reposted. Please check the original room."
      end

      def bridge_targets(community, source, payload)
        named = payload[:hub_target_room_id]
        rooms = if named
                  community.rooms.select { |room| room.id == named || room.include?(named) }
                else
                  community.topology.rooms_for(source.id)
                end
        excluded = Array(payload[:hub_exclude_endpoint_ids])
        rooms.flat_map do |room|
          room.targets_for(source).reject { |target| excluded.include?(target.id) }.map { |target| [room, target] }
        end.uniq { |_, target| target.id }
      end

      def post(target, source, payload)
        adapter = adapter_for(target)
        return nil if adapter.nil?

        native = target.adapter_name == :telegram && source.adapter_name == :telegram &&
                 source.account == target.account
        attachments = files_from(payload, native: native)
        return nil if attachments.any? { |file| !file.resolvable? && file.native_ref.to_s.empty? }

        body = Core::RichText.new(payload[:text], payload[:spans].map { |span| Core::Span.new(**span) })
        message = Core::Message.new(kind: :system, ref: nil, origin: target, body: body, attachments: attachments)
        receipt = adapter.deliver(message, target)
        return nil if receipt.nil?

        attribution = Core::Message.new(kind: :system, ref: nil, origin: target,
                                        body: attribution_for(payload, target, source))
        attributed = begin
          !adapter.deliver(attribution, target).nil?
        rescue StandardError => e
          @logger&.warn { "image reviews: approved image posted but attribution failed on #{target.id}: #{e.class}" }
          false
        end
        Publication.new(receipt: receipt, complete: attributed && Array(receipt.extra[:notes]).empty?)
      end

      def files_from(payload, native:)
        payload[:attachments].map do |file|
          attrs = file.reject { |key, _| key == :rehosted }
          if native && !file[:native_ref].to_s.empty?
            attrs[:url] = nil
          else
            attrs[:native_ref] = nil
          end
          Core::Attachment.new(**attrs)
        end
      end

      def attribution_for(payload, target, source)
        author = author_from(payload)
        name = user_label(author)
        text = "#{name} uploaded #{payload[:attachments].size == 1 ? 'this image' : 'these images'}."
        spans = [Core::Span.new(kind: :italic, begin_index: 0, end_index: text.length)]
        if target.adapter_name == source.adapter_name && target.account == source.account &&
           author.kind == :user && author.native_id
          key = :"#{target.adapter_name}_id_for_target"
          spans << Core::Span.new(kind: :mention, begin_index: 0, end_index: name.length,
                                 attributes: { key => author.native_id })
        end
        Core::RichText.new(text, spans)
      end

      def user_label(author)
        author.username ? "@#{author.username.delete_prefix('@')}" : author.any_name
      end

      def author_from(payload) = Core::Author.new(**payload[:author])
      def original_ref(row) = Core::MessageRef.new(row[:endpoint_id], row[:native_id])
      def adapter_for(endpoint) = @adapters[[endpoint.adapter_name, endpoint.account]]

      def close(row, state)
        @rows.where(id: row[:id]).update(state: state, payload: nil)
      end

      def fail_preparing_review(row)
        @rows.where(id: row[:id], state: "removing").update(state: "failed", payload: nil)
      rescue Sequel::Error => e
        @logger&.warn { "image reviews: could not mark a failed preparation: #{e.class}" }
      end

      def expire_files(community_id, payload)
        return unless @files && payload

        payload[:attachments].each do |file|
          next unless file[:rehosted]

          secret = File.basename(URI.parse(file[:url]).path, ".*")
          @files.mark_expired(secret: secret, community_id: community_id)
        rescue StandardError => e
          @logger&.warn { "image reviews: could not expire a rejected file: #{e.class}" }
        end
      end

      def record(community, endpoint, ref, action, subject, actor)
        @audit&.record(community: community.slug, source: "image_moderation", action: action,
                       adapter: endpoint.adapter_name, channel: endpoint.id, target_ref: ref,
                       subject: user_label(subject), subject_native_id: subject.native_id,
                       actor: actor && user_label(actor), actor_native_id: actor&.native_id)
      rescue StandardError => e
        @logger&.warn { "image reviews: could not record an audit event: #{e.class}" }
      end
    end
  end
end
