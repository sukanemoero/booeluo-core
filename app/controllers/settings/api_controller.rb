class Settings::ApiController < ApplicationController
  prepend_before_action { head :gone }

  def show; end
  def update; end
end
