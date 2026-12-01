# frozen_string_literal: true

require "json"
require "tempfile"
require "yaml"

RSpec.describe Sidekiq::JobAlert do
  let(:redis_url) { ENV.fetch("REDIS_URL", "redis://localhost:6379/15") }

  before do
    Sidekiq.configure_client do |config|
      config.redis = { url: redis_url }
    end
    Sidekiq.redis(&:flushdb)
  end

  after do
    Sidekiq.redis(&:flushdb)
  end

  it "has a version number" do
    expect(Sidekiq::JobAlert::VERSION).not_to be_nil
  end

  describe Sidekiq::JobAlert::Queue do
    it "returns zero counts when Redis is empty" do
      expect(described_class.all_job_cnt).to eq(0)
      expect(described_class.queue_job_cnt(:default)).to eq(0)
      expect(described_class.dead_job_cnt).to eq(0)
    end

    it "counts waiting jobs across all queues and per queue" do
      Sidekiq::Client.push("class" => "TestJob", "queue" => "default", "args" => [1])
      Sidekiq::Client.push("class" => "TestJob", "queue" => "default", "args" => [2])
      Sidekiq::Client.push("class" => "TestJob", "queue" => "low", "args" => [3])

      expect(described_class.all_job_cnt).to eq(3)
      expect(described_class.queue_job_cnt(:default)).to eq(2)
      expect(described_class.queue_job_cnt(:low)).to eq(1)
      expect(described_class.queue_job_cnt(:high)).to eq(0)
    end

    it "counts dead jobs in the dead set" do
      dead_set = Sidekiq::DeadSet.new
      dead_set.kill(JSON.dump("class" => "FailedJob", "queue" => "default", "args" => [1], "jid" => "dead-1"))
      dead_set.kill(JSON.dump("class" => "FailedJob", "queue" => "default", "args" => [2], "jid" => "dead-2"))

      expect(described_class.dead_job_cnt).to eq(2)
    end
  end

  describe Sidekiq::JobAlert::Notifier do
    let(:slack_notifier) { instance_double(Slack::Notifier, ping: nil) }
    let(:config_hash) do
      {
        webhook_url: "https://hooks.slack.com/services/T0/B0/XXX",
        username: "Sidekiq Job Alert",
        channel: "sidekiq-alert",
        link_names: "false",
        sidekiq_url: "https://example.com/admin/sidekiq",
        "alert_dead_jobs" => true,
        alert_dead_jobs: {
          message: "%<job_counter>d dead jobs.\n"
        },
        alert_total_waiting_jobs: {
          message: "There are %<job_counter>d waiting jobs.\n",
          all: { limit: 2 }
        },
        alert_each_waiting_job: {
          message: "%<job_counter>d waiting jobs in %<queue_name>s.\n",
          default: { limit: 1 }
        }
      }
    end

    around do |example|
      Tempfile.create(["sidekiq_job_alert", ".yml"]) do |file|
        file.write(YAML.dump(config_hash))
        file.flush
        @config_path = file.path
        example.run
      end
    end

    before do
      allow(Slack::Notifier).to receive(:new).and_return(slack_notifier)
    end

    it "does not send a Slack alert when counts are within limits" do
      Sidekiq::Client.push("class" => "TestJob", "queue" => "default", "args" => [1])

      described_class.new(@config_path).call

      expect(slack_notifier).not_to have_received(:ping)
    end

    it "sends a Slack alert for queue backlogs and dead jobs" do
      3.times { |i| Sidekiq::Client.push("class" => "TestJob", "queue" => "default", "args" => [i]) }
      Sidekiq::DeadSet.new.kill(
        JSON.dump("class" => "FailedJob", "queue" => "default", "args" => [1], "jid" => "dead-1")
      )

      described_class.new(@config_path).call

      expect(slack_notifier).to have_received(:ping).with(
        "1 dead jobs.\n" \
        "There are 3 waiting jobs.\n" \
        "3 waiting jobs in default.\n" \
        "https://example.com/admin/sidekiq"
      )
    end
  end
end
