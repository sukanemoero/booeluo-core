class UserController < ApplicationController
  prepend_before_action :retired_credential_route, only: %i[
    authenticate check create signup activate_user change_email change_password
    resend_confirmation reset_password
  ]

  layout "default"
  before_action :blocked_only, only: [ :update, :edit, :modify_blacklist ]
  before_action :janitor_only, only: [ :invites ]
  before_action :mod_only, only: [ :block, :unblock, :show_blocked_users ]
  before_action :post_member_only, only: [ :set_avatar ]
  before_action :no_anonymous, only: :show
  helper :post, :tag_subscription
  helper :avatar

  def autocomplete_name
    keyword = params[:term].to_s
    @users = User.where([ "name ILIKE ?", "*#{keyword}*".to_escaped_for_sql_like ]).order("LENGTH(name)", :name).limit(20).pluck(:name) if keyword.length >= 2
    respond_to do |format|
      format.json { render json: (@users || []) }
    end
  end

  # FIXME: this method is crap and only function as temporary workaround
  #        until I convert the controllers to resourceful version which is
  #        planned for 3.2 branch (at least 3.2.1).
  def remove_avatar
    # When removing other user's avatar, ensure current user is mod or higher.
    if @current_user.id != params[:id] && !@current_user.is_mod_or_higher?
      access_denied
      return
    end
    @user = User.find(params[:id])
    @user.avatar_post_id = nil
    if @user.save
      flash[:notice] = "Avatar removed"
    else
      flash[:notice] = "Failed removing avatar"
    end
    redirect_to action: :show, id: params[:id]
  end

  def show
    if params[:name]
      @user = User.find_by_name(params[:name])
    else
      @user = User.find(params[:id])
    end

    if @user.nil?
      redirect_to "/404"
    end
    if @current_user.is_mod_or_higher?
      @user_ips = @user.user_logs.order("created_at DESC").pluck("ip_addr").uniq
    end
    respond_to do |format|
      format.html
    end
  end

  def invites
    if request.post?
      if params[:member]
        begin
          @current_user.invite!(params[:member][:name], params[:member][:level])
          flash[:notice] = "User was invited"

        rescue ActiveRecord::RecordNotFound
          flash[:notice] = "Account not found"

        rescue User::NoInvites
          flash[:notice] = "You have no invites for use"

        rescue User::HasNegativeRecord
          flash[:notice] = "This use has a negative record and must be invited by an admin"
        end
      end

      redirect_to action: "invites"
    else
      @invited_users = User.where(invited_by: @current_user.id).order("name_normalized")
    end
  end

  def home
  end

  def index
    @users = User.with_params(params).paginate(per_page: 20, page: page_number)
    respond_to_list("users")
  end

  # TODO: merge with .authenticate
  def retired_credential_route
    head :gone
  end

  %i[authenticate check create signup activate_user change_email change_password
    resend_confirmation reset_password].each do |action|
    alias_method action, :retired_credential_route
  end

  def login
    respond_to { |format| format.html }
  end

  def logout
    Core::Session.for_token(session[:core_token]).delete_all
    reset_session
    @current_user = AnonymousUser.instance

    flash[:notice] = "You are now logged out"

    respond_to do |format|
      format.html { redirect_to root_path, status: :see_other }
      format.js
      format.json { head :no_content }
    end
  end

  def update
    if params[:commit] == "Cancel"
      redirect_to action: "home"
      return
    end

    if @current_user.update(user_params_for_update)
      respond_to_success("Account settings saved", action: "edit")
    else
      respond_to_error(@current_user, action: "edit")
    end
  end

  def modify_blacklist
    added_tags = params[:add] || []
    removed_tags = params[:remove] || []

    tags = @current_user.blacklisted_tags_array
    added_tags.each do |tag|
      tags << tag unless tags.include?(tag)
    end

    tags -= removed_tags

    if @current_user.update(blacklisted_tags: tags.join("\n"))
      respond_to_success("Tag blacklist updated", { action: "home" }, api: { result: @current_user.blacklisted_tags_array })
    else
      respond_to_error(@current_user, action: "edit")
    end
  end

  def remove_from_blacklist
  end

  def edit
    @user = @current_user
    render layout: "settings"
  end

  def block
    @user = User.find(params[:id])

    if request.post?
      if @user.is_mod_or_higher?
        flash[:notice] = "You can not ban other moderators or administrators"
        redirect_to action: "block"
        return
      end

      Ban.create(ban_params.merge(banned_by: @current_user.id, user_id: params[:id]))
      redirect_to action: "show_blocked_users"
    else
      @ban = Ban.new(user_id: @user.id, duration: "1")
    end
  end

  def unblock
    params[:user].keys.each do |user_id|
      Ban.where(user_id: user_id).destroy_all
    end

    redirect_to action: "show_blocked_users"
  end

  def show_blocked_users
    @users = User.includes(:ban).joins(:ban).order("bans.expires_at ASC")
    @ip_bans = IpBans.all
  end

  def set_avatar
    Core::IngestionGate.require_publication! if request.post?
    @user = @current_user
    if params[:user_id]
      @user = User.find(params[:user_id])
      respond_to_error("Not found", action: "index", status: 404) unless @user
    end

    if !@user.is_anonymous? && !@current_user.has_permission?(@user, :id)
      access_denied
      return
    end

    if request.post?
      if @user.set_avatar(params)
        redirect_to action: "show", id: @user.id
      else
        respond_to_error(@user, action: "home")
      end
    end

    if !@user.is_anonymous? && params[:id] == @user.avatar_post_id
      @old = params
    end

    @params = params
    @post = Post.find(params[:id])
  end

  private

  def ban_params
    params.require(:ban).permit(:reason, :duration)
  end

  def user_params_for_update
    params.require(:user).permit(:blacklisted_tags, :always_resize_images, :receive_dmails, :show_samples, :use_browser, :show_advanced_editing, :pool_browse_mode)
  end
end
