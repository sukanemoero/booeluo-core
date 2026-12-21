/* globals jQuery, notice */
import { Cookie } from 'src/cookie';

const $ = jQuery;

export default class User {
  init () {
    for (const form of document.querySelectorAll('form.need-signup')) {
      form.addEventListener('submit', this.run_login_onsubmit);
    }
  }

  run_login_onclick (event) {
    const loggedIn = this.run_login(true);
    if (loggedIn) {
      return true;
    }
    // Login is running, so stop the event.  Don't just return false; call stop(), so
    // event.stopped is available to the caller if we've been sent this message via
    // Element.dispatchEvent.
    event.stopPropagation();
    event.preventDefault();
    return false;
  }

  run_login_onsubmit = (event) => {
    // Set skip_complete_on_true, so if we don't need to login, we don't resubmit the
    // event; we just don't cancel it.
    const loggedIn = this.run_login(true);
    if (loggedIn) {
      return true;
    }
    event.stopPropagation();
    event.preventDefault();
    return false;
  };

  run_login (onlyCompleteOnLogin, complete) {
    if (Cookie.get('user_info') !== '') {
      if (!onlyCompleteOnLogin) {
        complete?.();
      }
      return true;
    }
    window.location.assign('/user/login');
    return false;
  }

  modify_blacklist (add, remove, success) {
    $.ajax('/user/modify_blacklist.json', {
      data: { add, remove },
      dataType: 'json',
      method: 'POST'
    }).done((resp) => {
      success?.(resp);
    }).fail((xhr) => {
      notice(`Error: ${xhr.responseJSON?.reason ?? 'unknown error'}`);
    });
  }

  set_pool_browse_mode (browseMode) {
    $.ajax('/user/update.json', {
      data: {
        user: {
          pool_browse_mode: browseMode
        }
      },
      dataType: 'json',
      method: 'POST'
    }).done((resp) => {
      window.location.reload();
    }).fail((xhr) => {
      notice(`Error: ${xhr.responseJSON?.reason ?? 'unknown error'}`);
    });
  }

  get_current_user_info () {
    const userInfo = Cookie.get('user_info');

    return userInfo
      ? userInfo.split(';')
      : null;
  }

  get_current_user_info_field (idx, def) {
    const userInfo = this.get_current_user_info();

    return userInfo?.[idx] ?? def;
  }

  get_current_user_id () {
    return parseInt(this.get_current_user_info_field(0, 0));
  }

  get_current_user_level () {
    return parseInt(this.get_current_user_info_field(1, 0));
  }

  get_use_browser () {
    return this.get_current_user_info_field(2, '0') === '1';
  }

  is_member_or_higher () {
    return this.get_current_user_level() >= 20;
  }

  is_mod_or_higher () {
    return this.get_current_user_level() >= 40;
  }
}
