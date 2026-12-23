namespace :core do
  namespace :ingestion do
    desc "Prune expired staged uploads and failure counts older than 30 days"
    task prune: :environment do
      Core::Ingestion.prune!
      Core::IngestionFailure.where("bucket < ?", 30.days.ago).in_batches(of: 500).delete_all
    end
  end

  namespace :execution do
    desc "Prune expired replay protection records after the retention window"
    task prune: :environment do
      Core::ExecutionRedemption.where("expires_at < ?", 30.days.ago).in_batches(of: 500).delete_all
    end
  end
end
