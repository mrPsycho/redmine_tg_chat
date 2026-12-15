require_relative '../test_helper'
require_relative '../../lib/redmine_tg_chat/patches/setting_patch'

class SettingPatchTest < ActiveSupport::TestCase
  def setup
    Setting.include(RedmineTgChat::Patches::SettingPatch) unless Setting.included_modules.include?(RedmineTgChat::Patches::SettingPatch)
  end

  def test_ensure_webhook_secret_preserves_generated_value_during_save
    Setting.plugin_redmine_tg_chat = {}
    Setting.stub(:find_by, nil) do
      setting = Setting.new(name: 'plugin_redmine_tg_chat', value: {
        'webhook_secret_encrypted' => ''
      })
      secret = RedmineTgChat::Configuration.ensure_webhook_secret!

      assert secret.present?
      assert_equal secret, RedmineTgChat::Configuration.webhook_secret
    end
  end

  def test_blank_ui_secret_preserves_existing_encrypted_value
    setting = Setting.new
    normalized = {}
    existing = { 'webhook_secret_encrypted' => 'existing-ciphertext' }

    setting.send(:encrypt_setting_secret, normalized, existing,
                 'webhook_secret', 'webhook_secret_encrypted', 'clear_webhook_secret')

    assert_equal 'existing-ciphertext', normalized['webhook_secret_encrypted']
  end

  def test_explicit_nonblank_encrypted_value_is_kept
    setting = Setting.new
    normalized = { 'webhook_secret_encrypted' => 'incoming-ciphertext' }

    setting.send(:encrypt_setting_secret, normalized,
                 { 'webhook_secret_encrypted' => 'existing-ciphertext' },
                 'webhook_secret', 'webhook_secret_encrypted', 'clear_webhook_secret')

    assert_equal 'incoming-ciphertext', normalized['webhook_secret_encrypted']
  end

  def test_clear_webhook_secret_clears_existing_value
    setting = Setting.new
    normalized = { 'clear_webhook_secret' => '1' }

    setting.send(:encrypt_setting_secret, normalized,
                 { 'webhook_secret_encrypted' => 'existing-ciphertext' },
                 'webhook_secret', 'webhook_secret_encrypted', 'clear_webhook_secret')

    assert_equal '', normalized['webhook_secret_encrypted']
  end
end
