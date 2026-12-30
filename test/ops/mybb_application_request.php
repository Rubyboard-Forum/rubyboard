<?php
// Only a disposable CLI fixture. Run the installed upstream entry point with
// synthetic request globals and an explicitly selected fixture user cookie.
if (PHP_SAPI !== 'cli' || getenv('DISPOSABLE_TEST') !== 'yes') {
    exit(2);
}
$root = realpath(getenv('MYBB_ROOT') ?: '');
$socket = getenv('DB_SOCKET');
$prefix = getenv('PREFIX');
if (!$root || !is_file($root.'/inc/config.php') || !$socket || $socket[0] !== '/' || !preg_match('/^[A-Za-z0-9_]{1,40}$/D', $prefix)) {
    exit(2);
}
require $root.'/inc/config.php';
$c = $config['database'];
if ($c['type'] !== 'mysqli' || $c['hostname'] !== 'localhost' || $c['database'] !== getenv('DB_NAME') ||
    $c['table_prefix'] !== $prefix || $c['username'] !== getenv('DB_USER')) {
    exit(2);
}
ini_set('mysqli.default_socket', $socket);
$actor = $argv[1] ?? '';
$entry = $argv[2] ?? '';
$query = $argv[3] ?? '';
if (!in_array($entry, ['index.php', 'forumdisplay.php', 'showthread.php', 'search.php', 'private.php', 'modcp.php', 'usercp.php', 'newthread.php', 'newreply.php', 'attachment.php', 'rebuild', 'fulltext'], true)) {
    exit(2);
}
$script = in_array($entry, ['rebuild', 'fulltext'], true) ? 'index.php' : $entry;
$_SERVER = array_merge($_SERVER, ['REQUEST_METHOD'=>'GET', 'HTTP_HOST'=>'mybb.example.invalid', 'SERVER_NAME'=>'mybb.example.invalid',
    'SERVER_PORT'=>443, 'HTTPS'=>'on', 'SCRIPT_NAME'=>'/'.$script, 'PHP_SELF'=>'/'.$script,
    'SCRIPT_FILENAME'=>$root.'/'.$script, 'REQUEST_URI'=>'/'.$script.($query === '' ? '' : '?'.$query),
    'QUERY_STRING'=>$query, 'REMOTE_ADDR'=>'127.0.0.1', 'HTTP_USER_AGENT'=>'Synthetic offline MyBB application test']);
parse_str($query, $_GET);
$_POST = [];
$_REQUEST = $_GET;
if ($actor !== 'guest') {
    $connection = new mysqli('localhost', $c['username'], $c['password'], $c['database'], 0, $socket);
    $statement = $connection->prepare('SELECT uid,loginkey FROM '.$prefix.'users WHERE username=?');
    $statement->bind_param('s', $actor);
    $statement->execute();
    $row = $statement->get_result()->fetch_assoc();
    if (!$row) {
        exit(3);
    }
    $_COOKIE['mybbuser'] = $row['uid'].'_'.$row['loginkey'];
    $statement->close();
    $connection->close();
}
chdir($root);
if ($entry !== 'rebuild' && $entry !== 'fulltext') {
    require $root.'/'.$entry;
    exit;
}

define('IN_MYBB', 1);
define('THIS_SCRIPT', 'index.php');
require $root.'/global.php';
if ((int)$mybb->usergroup['cancp'] !== 1) {
    exit(4);
}
if ($entry === 'fulltext') {
    if (!$db->supports_fulltext_boolean('posts') || !$db->supports_fulltext('threads')) {
        echo 'FULLTEXT_UNAVAILABLE';
        exit;
    }
    // The stock installer creates these indexes; recreate them with the
    // native database driver's methods on this stopped fixture only.
    foreach ([['posts','message'], ['threads','subject']] as [$table,$column]) {
        if ($db->is_fulltext($table,$column)) {
            $db->drop_index($table,$column);
        }
        $db->create_fulltext_index($table,$column);
    }
    $db->update_query('settings', ['value'=>'fulltext'], "name='searchtype'");
    rebuild_settings();
    echo 'FULLTEXT_READY';
    exit;
}

require_once MYBB_ROOT.'inc/functions_rebuild.php';
require_once MYBB_ROOT.'inc/functions_user.php';
$threads = $db->simple_select('threads','tid');
while ($row = $db->fetch_array($threads)) {
    rebuild_thread_counters((int)$row['tid']);
}
$forums = $db->simple_select('forums','fid');
while ($row = $db->fetch_array($forums)) {
    rebuild_forum_counters((int)$row['fid']);
}
// Equivalent to the stock ACP recount_user_posts/threads criteria, using the
// native DB connection. The ACP pagination/rendering is irrelevant here.
$users = $db->simple_select('users','uid');
while ($row = $db->fetch_array($users)) {
    $id = (int)$row['uid'];
    $posts = $db->query('SELECT COUNT(p.pid) AS count FROM '.TABLE_PREFIX.'posts p JOIN '.TABLE_PREFIX.'threads t ON t.tid=p.tid JOIN '.TABLE_PREFIX.'forums f ON f.fid=p.fid WHERE p.uid='.$id.' AND t.visible>0 AND p.visible>0 AND f.usepostcounts<>0');
    $topics = $db->query('SELECT COUNT(t.tid) AS count FROM '.TABLE_PREFIX.'threads t JOIN '.TABLE_PREFIX.'forums f ON f.fid=t.fid WHERE t.uid='.$id." AND t.visible>0 AND t.closed NOT LIKE 'moved|%' AND f.usethreadcounts<>0");
    $db->update_query('users', ['postnum'=>(int)$db->fetch_field($posts,'count'), 'threadnum'=>(int)$db->fetch_field($topics,'count')], 'uid='.$id);
    update_pm_count($id);
}
rebuild_stats();
$cache->update_usergroups();
$cache->update_forums();
$cache->update_forumpermissions();
$cache->update_moderators();
$cache->update_stats();
rebuild_settings();
echo 'REBUILD_READY';
