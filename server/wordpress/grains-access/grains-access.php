<?php
/**
 * Plugin Name: Colour Store Grains Access
 * Description: Mobile-number requests and manual approval for Grains.
 * Version: 0.2.0
 * Requires PHP: 8.0
 */
defined('ABSPATH') || exit;
function grains_table() { global $wpdb; return $wpdb->prefix . 'grains_requests'; }
register_activation_hook(__FILE__, function () {
    global $wpdb;
    require_once ABSPATH . 'wp-admin/includes/upgrade.php';
    $table=grains_table(); $charset=$wpdb->get_charset_collate();
    dbDelta("CREATE TABLE $table (
        id bigint unsigned NOT NULL AUTO_INCREMENT,
        phone varchar(16) NOT NULL,
        token_hash char(64) NOT NULL,
        platform varchar(12) NOT NULL,
        status varchar(12) NOT NULL DEFAULT 'pending',
        created_at datetime NOT NULL,
        last_seen datetime NOT NULL,
        expires_at datetime DEFAULT NULL,
        PRIMARY KEY  (id),
        UNIQUE KEY token_hash (token_hash),
        KEY phone (phone),
        KEY status (status)
    ) $charset;");
});
function grains_hash($v) { return hash_hmac('sha256',$v,wp_salt('auth')); }
function grains_reply($data,$status=200) {
    $r=new WP_REST_Response($data,$status);
    $r->header('Cache-Control','no-store, private');
    return $r;
}
function grains_limit($kind,$maximum,$global_max) {
    $key='grains_'.$kind.'_'.substr(grains_hash((string)($_SERVER['REMOTE_ADDR']??'unknown')),0,24);
    $g='grains_'.$kind.'_total';
    $n=(int)get_transient($key); $total=(int)get_transient($g);
    if($n >= $maximum || $total >= $global_max) return false;
    set_transient($key,$n+1,10*MINUTE_IN_SECONDS);
    set_transient($g,$total+1,10*MINUTE_IN_SECONDS);
    return true;
}
function grains_status($row) {
    if (!$row) return 'unknown';
    if ($row->status==='active' && $row->expires_at && strtotime($row->expires_at.' UTC')<=time()) return 'expired';
    return $row->status;
}
function grains_license_api(WP_REST_Request $r) {
    global $wpdb;
    if(!is_ssl()) return grains_reply(['error'=>'https_required'],403);
    $table=grains_table(); $p=$r->get_json_params();
    if(!is_array($p)) return grains_reply(['error'=>'invalid_request'],400);
    $token=$p['token']??'';
    if(!is_string($token)||!preg_match('/^[a-f0-9]{64}$/D',$token)) return grains_reply(['error'=>'invalid_request'],400);
    $hash=grains_hash('device:'.$token); $now=gmdate('Y-m-d H:i:s');
    $row=$wpdb->get_row($wpdb->prepare("SELECT * FROM $table WHERE token_hash=%s",$hash));
    if($r->get_route()==='/grains/v2/request' && !$row) {
        if(!grains_limit('request',12,200)) return grains_reply(['error'=>'try_later'],429);
        $phone=$p['phone']??''; $platform=$p['platform']??'';
        if(!is_string($phone)||!preg_match('/^\+91[6-9][0-9]{9}$/D',$phone)||
           !is_string($platform)||!in_array($platform,['android','ios'],true))
            return grains_reply(['error'=>'invalid_request'],400);
        $wpdb->query($wpdb->prepare("INSERT IGNORE INTO $table (phone,token_hash,platform,status,created_at,last_seen) VALUES (%s,%s,%s,'pending',%s,%s)",$phone,$hash,$platform,$now,$now));
        $row=$wpdb->get_row($wpdb->prepare("SELECT * FROM $table WHERE token_hash=%s",$hash));
        if(!$row) return grains_reply(['error'=>'unavailable'],503);
    }
    if(!$row) return grains_reply(['status'=>'unknown','lease_seconds'=>0]);
    $status=grains_status($row);
    if($status!=='active' || !$row->last_seen || strtotime($row->last_seen.' UTC')<time()-300) {
        $wpdb->update($table,['last_seen'=>$now],['id'=>$row->id],['%s'],['%d']);
    }
    $lease=$status==='active'?DAY_IN_SECONDS:0;
    if($lease && $row->expires_at) $lease=min($lease,max(0,strtotime($row->expires_at.' UTC')-time()));
    return grains_reply(['status'=>$status,'lease_seconds'=>$lease]);
}
add_action('rest_api_init',function(){
    foreach(['request','check'] as $action) register_rest_route('grains/v2','/'.$action,[
        'methods'=>'POST','callback'=>'grains_license_api','permission_callback'=>'__return_true'
    ]);
});
add_action('admin_menu',function(){
    add_menu_page('Grains Access','Grains Access','manage_options','grains-access','grains_admin','dashicons-lock',57);
});
function grains_admin() {
    if(!current_user_can('manage_options')) wp_die('Forbidden');
    global $wpdb; $table=grains_table(); $notice='';
    if($_SERVER['REQUEST_METHOD']==='POST') {
        check_admin_referer('grains_admin');
        $action=sanitize_key(wp_unslash($_POST['grains_action']??''));
        $id=absint($_POST['id']??0);
        $row=$wpdb->get_row($wpdb->prepare("SELECT * FROM $table WHERE id=%d",$id));
        if($row && $action==='approve') {
            $days=absint($_POST['days']??0);
            if($days>3650) $notice='Invalid expiry.';
            else {
                // Block any other approved installation claiming the same number.
                // This is a private beta: the number itself is NOT verified by OTP.
                $lock='grains_phone_'.substr(grains_hash($row->phone),0,40);
                $got=$wpdb->get_var($wpdb->prepare('SELECT GET_LOCK(%s, 3)',$lock));
                if((string)$got!=='1') $notice='Busy. Please retry.';
                else {
                    try {
                        $wpdb->query('START TRANSACTION');
                        $a=$wpdb->query($wpdb->prepare("UPDATE $table SET status='blocked' WHERE phone=%s AND id<>%d AND status='active'",$row->phone,$id));
                        $b=$wpdb->update($table,['status'=>'active','expires_at'=>$days?gmdate('Y-m-d H:i:s',time()+$days*DAY_IN_SECONDS):null],['id'=>$id]);
                        if($a===false || $b===false) { $wpdb->query('ROLLBACK'); $notice='Approval failed.'; }
                        else { $wpdb->query('COMMIT'); $notice='Access approved.'; }
                    } finally { $wpdb->get_var($wpdb->prepare('SELECT RELEASE_LOCK(%s)',$lock)); }
                }
            }
        } elseif($row && in_array($action,['block','reject'],true)) {
            $wpdb->update($table,['status'=>$action==='block'?'blocked':'rejected'],['id'=>$id]);
            $notice='Access updated.';
        }
    }
    $rows=$wpdb->get_results("SELECT * FROM $table ORDER BY CASE WHEN status='pending' THEN 0 ELSE 1 END, id DESC LIMIT 500");
    ?>
    <div class="wrap"><h1>grains. — Access</h1>
    <p>Approve only people you recognize. Mobile numbers are self-reported, not OTP verified. Photos remain on the device.</p>
    <?php if($notice): ?><div class="notice notice-info"><p><?php echo esc_html($notice); ?></p></div><?php endif; ?>
    <style>.grains-grid{display:grid;gap:12px;max-width:850px}.grains-user{background:#fff;border:1px solid #ddd;border-radius:8px;padding:16px}.grains-user form{display:flex;gap:8px;align-items:center;flex-wrap:wrap;margin-top:10px}.grains-user h2{margin:0 0 8px}.grains-user p{margin:4px 0}.grains-user select{max-width:130px}</style>
    <div class="grains-grid">
    <?php if(!$rows): ?><p>No requests yet.</p><?php endif; ?>
    <?php foreach($rows as $row): $status=grains_status($row); ?>
    <div class="grains-user"><h2><?php echo esc_html($row->phone); ?></h2>
      <p><strong><?php echo esc_html(ucfirst($status)); ?></strong> · <?php echo esc_html($row->platform); ?></p>
      <p>Requested: <?php echo esc_html($row->created_at); ?> UTC · Last seen: <?php echo esc_html($row->last_seen); ?> UTC</p>
      <p>Expires: <?php echo esc_html($row->expires_at?:'None set'); ?></p>
      <form method="post"><?php wp_nonce_field('grains_admin'); ?>
      <input type="hidden" name="id" value="<?php echo esc_attr($row->id); ?>">
      <?php if($status!=='active'): ?>
        <select name="days" aria-label="Access period"><option value="0">Lifetime</option><option value="7">7 days</option><option value="30">30 days</option><option value="365">1 year</option></select>
        <button class="button button-primary" name="grains_action" value="approve"><?php echo $status==='pending'?'Approve':'Reactivate'; ?></button>
      <?php endif; ?>
      <?php if($status==='pending'): ?><button class="button" name="grains_action" value="reject">Reject</button><?php endif; ?>
      <?php if($status==='active'): ?><button class="button" name="grains_action" value="block">Block</button><?php endif; ?>
      </form></div>
    <?php endforeach; ?>
    </div></div><?php
}
