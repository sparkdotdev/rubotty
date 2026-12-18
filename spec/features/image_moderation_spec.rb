# frozen_string_literal: true

require "spec_helper"

RSpec.describe Rubotty::Features::ImageModeration do
  let(:service) { instance_double(Rubotty::ControlPlane::ImageReviews, hold: nil) }
  let(:feature) { described_class.new(service: service) }
  let(:community) { Struct.new(:id).new(1) }

  def inspect_message(platform, text, **attributes)
    origin = endpoint("group", adapter: platform)
    context = Rubotty::Features::Context.new(message: message(origin, text: text, **attributes), community: community)
    feature.call(context)
  end

  it "holds direct HTTPS image links on text-only adapters" do
    %i[irc xmpp].each do |platform|
      expect(inspect_message(platform, "https://cdn.example/photo.JPG?size=full")).to be_halt
    end
    expect(service).to have_received(:hold).twice do |context|
      expect(context.message.body.text).to be_empty
      expect(context.message.attachments.first.filename).to eq("photo.JPG")
    end
  end

  it "leaves ordinary discussion, malformed links and HTTP links alone" do
    ["see https://cdn.example/photo.jpg", "http://cdn.example/photo.jpg", "https://cdn.example/page"].each do |text|
      expect(inspect_message(:irc, text)).not_to be_halt
    end
    expect(inspect_message(:telegram, "https://cdn.example/photo.jpg")).not_to be_halt
    expect(service).not_to have_received(:hold)
  end

  it "recognises image documents without a declared MIME type" do
    file = Rubotty::Core::Attachment.new(kind: :document, filename: "image.webp")
    expect(inspect_message(:discord, "caption", attachments: [file])).to be_halt
    expect(service).to have_received(:hold).once
  end

  it "leaves images posted by bots alone" do
    expect(inspect_message(:telegram, "caption", attachments: [photo_attachment],
                           author: author(bot: true))).not_to be_halt
    expect(service).not_to have_received(:hold)
  end
end
