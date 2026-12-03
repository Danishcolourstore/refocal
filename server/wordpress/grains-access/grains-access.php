<?php
/**
 * Plugin Name: Colour Store Grains Access
 * Description: Private activation codes and device access for Grains.
 * Version: 0.1.0
 * Requires PHP: 8.0
 */
defined('ABSPATH') || exit;

function grains_table() {
    global $wpdb;
    return $wpdb->prefix . 'grains_licenses';
}
register_activation_hook(__FILE__, function () {
    global $wpdb;
    require_once ABSPATH . 'wp-admin/includes/upgrade.php';
    $table = grains_table();
    $charset = $wpdb->get_charset_collate();
    dbDelta("CREATE TABLE $table (
        id bigint unsigned NOT NULL AUTO_INCREMENT,
        label varchar(120) NOT NULL,
        code_hash char(64) NOT NULL,
        token_hash char(64) DEFAULT NULL,
        platform varchar(12) NOT NULL DEFAULT '',
        status varchar(12) NOT NULL DEFAULT 'active',
        created_at datetime NOT NULL,
        activated_at datetime DEFAULT NULL,
        last_seen datetime DEFAULT NULL,
        expires_at datetime DEFAULT NULL,
        PRIMARY KEY  (id),
        UNIQUE KEY code_hash (code_hash),
        UNIQUE KEY token_hash (token_hash)
    ) $charset;");
});
function grains_hash($value) {
    return hash_hmac('sha256', $value, wp_salt('auth'));
}
function grains_code() {
    $alphabet = '23456789ABCDEFGHJKLMNPQRSTUVWXYZ';
    $code = 'CS-';
    for ($i = 0; $i < 8; $i++) $code .= $alphabet[random_int(0, strlen($alphabet)-1)];
    return $code;
}
function grains_response($data, $status = 200) {
    $r = new WP_REST_Response($data, $status);
    $r->header('Cache-Control', 'no-store, private');
    return $r;
}
function grains_valid($row) {
    return $row && $row->status === 'active'
        && (!$row->expires_at || strtotime($row->expires_at . ' UTC') > time());
}
function grains_throttle_activation() {
    // IP-derived, short-lived counter; never store the address itself.
    // A production reverse proxy should also rate-limit this route.
    $ip = (string)($_SERVER['REMOTE_ADDR'] ?? 'unknown');
    $key = 'grains_a_' . substr(grains_hash($ip), 0, 32);
    $n = (int)get_transient($key);
    $total = (int)get_transient('grains_activation_global');
    if ($n >= 12 || $total >= 200) return false;
    set_transient($key, $n+1, 10*MINUTE_IN_SECONDS);
    set_transient('grains_activation_global', $total+1, 10*MINUTE_IN_SECONDS);
    return true;
}
function grains_license_api(WP_REST_Request $r) {
    global $wpdb;
    if (!is_ssl()) return grains_response(['error'=>'https_required'], 403);
    $table = grains_table();
    $p = $r->get_json_params();
    if (!is_array($p)) return grains_response(['error'=>'invalid_request'], 400);
    $token = $p['token'] ?? '';
    if (!is_string($token) || !preg_match('/^[a-f0-9]{64}$/D', $token))
        return grains_response(['error'=>'invalid_request'], 400);
    $token_hash = grains_hash('device:' . $token);
    $now = gmdate('Y-m-d H:i:s');
    if ($r->get_route() === '/grains/v1/activate') {
        if (!grains_throttle_activation()) return grains_response(['error'=>'try_later'],429);
        $code = $p['code'] ?? '';
        $platform = $p['platform'] ?? '';
        if (!is_string($code) || !is_string($platform) ||
            !in_array($platform, ['android','ios'],true))
            return grains_response(['error'=>'invalid_request'],400);
        $code = strtoupper(trim($code));
        if (!preg_match('/^CS-[23456789ABCDEFGHJKLMNPQRSTUVWXYZ]{8}$/D',$code))
            return grains_response(['error'=>'invalid_code'],403);
        $hash = grains_hash('code:' . $code);
        $row = $wpdb->get_row($wpdb->prepare("SELECT * FROM $table WHERE code_hash=%s", $hash));
        if (!grains_valid($row)) return grains_response(['error'=>'access_denied'],403);
        if ($row->token_hash && !hash_equals($row->token_hash,$token_hash))
            return grains_response(['error'=>'access_denied'],403);
        if (!$row->token_hash) {
            // Atomic claim prevents two different devices using one code.
            $wpdb->query($wpdb->prepare("UPDATE $table SET token_hash=%s,platform=%s,activated_at=%s,last_seen=%s
                WHERE id=%d AND token_hash IS NULL AND status='active' AND (expires_at IS NULL OR expires_at>%s)",
                $token_hash,$platform,$now,$now,$row->id,$now));
        }
    }
    $row = $wpdb->get_row($wpdb->prepare("SELECT * FROM $table WHERE token_hash=%s",$token_hash));
    if (!grains_valid($row)) return grains_response(['error'=>'access_denied'],403);
    if ($r->get_route() === '/grains/v1/activate' && !hash_equals($row->code_hash,$hash))
        return grains_response(['error'=>'access_denied'],403);
    $wpdb->update($table,['last_seen'=>$now],['id'=>$row->id],['%s'],['%d']);
    $lease = time()+DAY_IN_SECONDS;
    if ($row->expires_at) $lease = min($lease,strtotime($row->expires_at . ' UTC'));
    return grains_response(['active'=>true,'lease_seconds'=>max(0,$lease-time())]);
}
add_action('rest_api_init', function () {
    foreach (['activate','check'] as $action) register_rest_route('grains/v1','/'.$action,[
        'methods'=>'POST','callback'=>'grains_license_api','permission_callback'=>'__return_true'
    ]);
});
add_action('admin_menu', function () {
    add_menu_page('Grains access','Grains Access','manage_options','grains-access','grains_admin','dashicons-lock',57);
});
function grains_admin() {
    if (!current_user_can('manage_options')) wp_die('Forbidden');
    global $wpdb;
    $table=grains_table();
    $new_code='';
    $notice='';
    if ($_SERVER['REQUEST_METHOD']==='POST') {
        check_admin_referer('grains_admin');
        $action=sanitize_key(wp_unslash($_POST['grains_action'] ?? ''));
        if ($action==='create') {
            $label=sanitize_text_field(wp_unslash($_POST['label'] ?? ''));
            $days=absint($_POST['days'] ?? 0);
            if (!$label || strlen($label)>120 || $days>3650) {
                $notice='Enter a name and valid expiry.';
            } else {
                for($i=0;$i<3;$i++) {
                    $code=grains_code();
                    $ok=$wpdb->insert($table,[
                        'label'=>$label,'code_hash'=>grains_hash('code:'.$code),
                        'status'=>'active','created_at'=>gmdate('Y-m-d H:i:s'),
                        'expires_at'=>$days?gmdate('Y-m-d H:i:s',time()+$days*DAY_IN_SECONDS):null
                    ]);
                    if($ok) {$new_code=$code;break;}
                }
                if(!$new_code) $notice='Could not create code.';
            }
        } elseif(in_array($action,['block','enable'],true)) {
            $wpdb->update($table,['status'=>$action==='block'?'blocked':'active'],['id'=>absint($_POST['id']??0)],['%s'],['%d']);
            $notice='Access updated.';
        }
    }
    $rows=$wpdb->get_results("SELECT * FROM $table ORDER BY id DESC LIMIT 500");
    ?>
    <div class="wrap"><h1>grains. — Colour Store Access</h1>
    <p>One code, one installation. Photos never pass through this service.</p>
    <?php if($notice): ?><p><?php echo esc_html($notice); ?></p><?php endif; ?>
    <?php if($new_code): ?><div class="notice notice-success"><p>Copy this code now (shown only once): <strong style="font-size:22px"><?php echo esc_html($new_code); ?></strong></p></div><?php endif; ?>
    <form method="post" style="background:#fff;padding:20px;margin:20px 0">
    <?php wp_nonce_field('grains_admin'); ?>
    <input type="hidden" name="grains_action" value="create">
    <label>Recipient <input name="label" maxlength="120" required placeholder="Name"></label>
    <label>Expiry in days (0 = lifetime) <input type="number" name="days" min="0" max="3650" value="0" required></label>
    <?php submit_button('Generate activation code','primary','submit',false); ?>
    </form>
    <table class="widefat striped"><thead><tr><th>Recipient</th><th>Platform</th><th>Access</th><th>Activated (UTC)</th><th>Last seen (UTC)</th><th>Expires (UTC)</th><th>Control</th></tr></thead><tbody>
    <?php foreach($rows as $row): ?>
    <tr><td><?php echo esc_html($row->label); ?></td>
    <td><?php echo esc_html($row->platform ?: 'Not installed'); ?></td>
    <td><?php echo esc_html(!grains_valid($row)?($row->status==='blocked'?'Blocked':'Expired'):($row->token_hash?'Active':'Unused')); ?></td>
    <td><?php echo esc_html($row->activated_at ?: '—'); ?></td>
    <td><?php echo esc_html($row->last_seen ?: '—'); ?></td>
    <td><?php echo esc_html($row->expires_at ?: 'Lifetime'); ?></td>
    <td><form method="post"><?php wp_nonce_field('grains_admin'); ?>
    <input type="hidden" name="id" value="<?php echo esc_attr($row->id); ?>">
    <input type="hidden" name="grains_action" value="<?php echo $row->status==='blocked'?'enable':'block'; ?>">
    <button class="button"><?php echo $row->status==='blocked'?'Reactivate':'Block'; ?></button></form></td></tr>
    <?php endforeach; ?>
    </tbody></table></div>
    <?php
}
