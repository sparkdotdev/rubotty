# frozen_string_literal: true

require "spec_helper"

RSpec.describe Rubotty::ControlPlane::ImageReviews, :control_plane do
  let(:seeded) { seeded_sample }
  let(:db) { seeded[0] }
  let(:models) { seeded[1] }
  let(:registry) { Rubotty::ControlPlane::Registry.build(models: models, accounts: sample_model.accounts) }
  let(:community) { registry.current.communities.first }
  let(:channel) { community.channels.find { |item| item.adapter == platform } }
  let(:source) { channel.endpoint }
  let(:platform) { :telegram }
  let(:adapter) { Fakes::RecordingAdapter.new }
  let(:storage) { Rubotty::Storage::Memory.new }
  let(:notifier) { instance_double(Rubotty::ControlPlane::AdminNotifier) }
  let(:rehoster) { instance_double(Rubotty::Core::AttachmentRehoster) }
  let(:now) { [Time.now] }
  let(:reviewer) { author(native_id: "operator", username: "moderator") }
  let(:membership) { Rubotty::ControlPlane::AdminReach::Membership.new(community: models.community[community.id]) }
  let(:review_file) { photo_attachment(native_ref: "telegram-id") }
  let(:upload) { message(source, text: rich("caption", span(:bold, 0, 7)), attachments: [review_file]) }
  let(:context) do
    Rubotty::Features::Context.new(message: upload, community: community, channel: channel)
  end
  let(:service) do
    described_class.new(db: db, registry: registry, adapters: { [platform, source.account] => adapter },
                        storage: storage, notifier: notifier, rehoster: rehoster,
                        clock: -> { now[0] })
  end
  let(:feature) { Rubotty::Features::ImageModeration.new(service: service) }
  let(:rows) { db[:image_reviews] }

  before do
    allow(adapter).to receive(:capabilities_for).with(source)
      .and_return(Rubotty::Adapters::Capabilities.new(deletes: true, moderation: [:delete]))
    allow(adapter).to receive(:moderate) do |command, endpoint, native_id|
      expect(command.action).to eq(:delete)
      adapter.delete(endpoint, native_id)
      Rubotty::Core::Moderation::Result.new(endpoint_id: endpoint.id, status: :done)
    end
    allow(rehoster).to receive(:rehost).and_return("https://files.example/filestorage/opaque.jpg")
    allow(notifier).to receive(:notify_operators!).and_return(
      Rubotty::ControlPlane::AdminNotifier::Delivery.new(audience: 1, reached: 1)
    )
    allow(notifier).to receive(:operator_candidates).and_return([])
  end

  def answer(verb, memberships: [membership])
    service.answer(text: "/#{verb}-image #{rows.first[:code]}", memberships: memberships, author: reviewer)
  end

  it "leaves uploads alone by default in the actual pipeline" do
    pipeline = Rubotty::Features::Pipeline.new(features: [feature], registry: registry)
    pipeline.handle(upload)
    expect(rows.count).to eq(0)
    expect(adapter.deleted).to be_empty
  end

  it "holds a photo, privately notifies operators, and accepts only one decision" do
    expect(feature.call(context)).to be_halt
    expect(adapter.deleted).to eq([[source.id, "1"]])
    expect(adapter.delivered).to be_empty
    expect(rows.first[:state]).to eq("pending")
    expect(notifier).to have_received(:notify_operators!).with(community_id: community.id,
      dm_only: true, text: a_string_including("/approve-image", "/reject-image", "https://files.example"))
    expect(answer("approve", memberships: [])).to include("unavailable")
    expect(answer("approve")).to include("approved and reposted")
    expect(answer("approve")).to include("already")
    image, attribution = adapter.delivered_to(source.id)
    expect(image.attachments.first.native_ref).to eq("telegram-id")
    expect(image.body.spans.map(&:kind)).to include(:bold)
    expect(attribution.body.text).to eq("@ada uploaded this image.")
    expect(attribution.body.spans.map(&:kind)).to contain_exactly(:italic, :mention)
    expect(rows.first[:payload]).to be_nil
  end

  it "DMs a native Telegram preview without exposing the source file URL" do
    allow(rehoster).to receive(:rehost).and_return(nil)
    allow(notifier).to receive(:notify_operators!) do |**_args, &preview|
      expect(preview.call(adapter: "telegram", native_id: "123")).to be(true)
      Rubotty::ControlPlane::AdminNotifier::Delivery.new(audience: 1, reached: 1)
    end
    feature.call(context)
    destination, preview = adapter.delivered.last
    expect(destination).to start_with("image-review-dm:")
    expect(preview.attachments.first.native_ref).to eq("telegram-id")
    expect(preview.attachments.first.url).to be_nil
    expect(preview.body.text).to include("/approve-image")
  end

  it "removes each original in a Telegram album and never reposts a refused image" do
    album = upload.with(raw: { "rubotty_album_message_ids" => %w[1 2 3] })
    service.hold(Rubotty::Features::Context.new(message: album, community: community, channel: channel))
    expect(adapter.deleted).to eq(%w[1 2 3].map { |id| [source.id, id] })
    expect(answer("reject")).to include("refused")
    expect(adapter.delivered).to be_empty
    expect(rows.first[:payload]).to be_nil
  end

  it "deduplicates repeated updates and expires unanswered reviews" do
    twice = -> { feature.call(context) }
    2.times { twice.call }
    expect(adapter.deleted.size).to eq(1)
    now[0] += described_class::TTL + 1
    expect(answer("approve")).to include("unavailable")
    expect(service.prune).to eq(1)
  end

  it "does not queue text or non-image documents" do
    voice = upload.with(attachments: [Rubotty::Core::Attachment.new(kind: :voice)])
    expect(feature.call(Rubotty::Features::Context.new(message: voice, community: community))).not_to be_halt
    expect(rows.count).to eq(0)
  end

  it "accepts a review decision through the existing authenticated DM console" do
    flow = Rubotty::ControlPlane::OperatorFlow.new(models: models, registry: registry, logger: Rubotty::Log.null)
    console = Rubotty::ControlPlane::OperatorConsole.new(operator_flow: flow, image_reviews: service)
    feature.call(context)
    text = "/approve-image #{rows.first[:code]}"

    expect(console.handle_dm(adapter: :telegram, account: "telegram", author: author(native_id: "999999"),
      text: text)).to include("unavailable")
    owner = author(native_id: "80000012", username: "sample_owner")
    expect(console.handle_dm(adapter: :telegram, account: "telegram", author: owner, text: text)).to include("approved and reposted")
  end

  context "from another adapter" do
    let(:platform) { :discord }
    let(:review_file) { Rubotty::Core::Attachment.new(kind: :document, mime_type: "image/png", url: "https://cdn.example/a.png") }

    it "retains an image document before deletion and uploads the retained copy on approval" do
      expect(rehoster).to receive(:rehost).ordered.and_return("https://files.example/filestorage/opaque.png")
      expect(adapter).to receive(:delete).ordered.and_call_original
      expect(feature.call(context)).to be_halt
      expect(answer("approve")).to include("approved and reposted")
      image, attribution = adapter.delivered_to(source.id)
      expect(image.attachments.first.url).to eq("https://files.example/filestorage/opaque.png")
      expect(attribution.body.spans.last.attributes).to eq(discord_id_for_target: "u1")
    end
  end
end
