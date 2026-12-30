<?php
// This CLI fixture invokes phpBB's own synchronization, index and ACL code
// only on a fresh synthetic 3.3 installation loaded by phpbb_application.rb.
if (PHP_SAPI !== 'cli' || getenv('DISPOSABLE_TEST') !== 'yes' || $argc !== 3) {
    throw new RuntimeException('Use DISPOSABLE_TEST=yes and phase + private scratch directory');
}
$phase = $argv[1];
$root = realpath($argv[2]);
if (!$root || !is_file($root . '/ids.json') || !is_file($root . '/phpBB3/config.php')) {
    throw new RuntimeException('Missing synthetic move receipt or native clone');
}
$ids = json_decode(file_get_contents($root . '/ids.json'), true, flags: JSON_THROW_ON_ERROR);
chdir($root . '/phpBB3');
$_SERVER['HTTP_HOST'] = 'localhost';
$_SERVER['REMOTE_ADDR'] = '127.0.0.1';
$_SERVER['SERVER_PORT'] = (int) (getenv('LAB_PORT') ?: '39487');
$_SERVER['REQUEST_METHOD'] = 'GET';
$_SERVER['SCRIPT_NAME'] = '/index.php';
$_SERVER['PHP_SELF'] = '/index.php';
$_SERVER['REQUEST_URI'] = '/index.php';
define('IN_PHPBB', true);
$phpbb_root_path = './';
$phpEx = 'php';
require './common.php';
require './includes/functions_admin.php';
require './includes/functions_user.php';
require './includes/acp/auth.php';
if ($config['sitename'] !== 'Synthetic native history rehearsal' || !str_starts_with($config['version'], '3.3.')) {
    throw new RuntimeException('Expected dedicated synthetic phpBB 3.3 board');
}

function check_fixture($condition, $message) {
    if (!$condition) { throw new RuntimeException($message); }
}
function one_row($sql) {
    global $db;
    $result = $db->sql_query($sql);
    $row = $db->sql_fetchrow($result);
    check_fixture($row && !$db->sql_fetchrow($result), 'Expected one fixture row');
    $db->sql_freeresult($result);
    return $row;
}
function native_groups($names) {
    global $db;
    $groups = [];
    foreach ($names as $name) {
        $row = one_row("SELECT group_id FROM " . GROUPS_TABLE . " WHERE group_name='" . $db->sql_escape($name) . "'");
        $groups[$name] = (int) $row['group_id'];
    }
    return $groups;
}
function count_rows($table, $condition = '1=1') {
    return (int) one_row('SELECT COUNT(*) AS count_rows FROM ' . $table . ' WHERE ' . $condition)['count_rows'];
}
function rebuild_counts($ids, $after_reply = false) {
    global $db, $config;
    sync('topic', 'topic_id', array_values($ids['topic']), true, true);
    sync('forum', 'forum_id', array_values($ids['forum']), true, true);
    // Same predicates used by phpBB's ACP statistics resynchronization.
    $totals = [
        'num_posts' => count_rows(POSTS_TABLE, 'post_visibility=' . ITEM_APPROVED),
        'num_topics' => count_rows(TOPICS_TABLE, 'topic_visibility=' . ITEM_APPROVED),
        'num_users' => count_rows(USERS_TABLE, 'user_type IN (' . USER_NORMAL . ',' . USER_FOUNDER . ')'),
    ];
    foreach ($totals as $name => $count) { $config->set($name, $count, false); }
    update_last_username();
    foreach ([1 => [4 + (int) $after_reply, 2], 2 => [2, 1]] as $source => $counts) {
        $row = one_row('SELECT forum_posts_approved,forum_topics_approved FROM ' . FORUMS_TABLE . ' WHERE forum_id=' . (int) $ids['forum'][$source]);
        check_fixture([(int) $row['forum_posts_approved'], (int) $row['forum_topics_approved']] === $counts, 'Rebuilt forum counters differ');
    }
    foreach ([1 => 3 + (int) $after_reply, 2 => 1, 3 => 2] as $source => $count) {
        $row = one_row('SELECT topic_posts_approved,topic_status FROM ' . TOPICS_TABLE . ' WHERE topic_id=' . (int) $ids['topic'][$source]);
        check_fixture((int) $row['topic_posts_approved'] === $count, 'Rebuilt topic counter differs');
        if ($source === 2) { check_fixture((int) $row['topic_status'] === ITEM_LOCKED, 'Imported lock was lost'); }
    }
    echo json_encode(['board_totals' => $totals]) . PHP_EOL;
}
function search_word_exists($term, $post = null) {
    global $db;
    $where = "w.word_text='" . $db->sql_escape($term) . "'";
    if ($post !== null) {
        $where .= ' AND m.post_id=' . (int) $post;
    }
    return count_rows(SEARCH_WORDLIST_TABLE . ' w JOIN ' . SEARCH_WORDMATCH_TABLE . ' m ON m.word_id=w.word_id', $where) > 0;
}
function rebuild_index() {
    global $db, $config, $phpbb_root_path, $phpEx, $auth, $user, $phpbb_dispatcher;
    check_fixture($config['search_type'] === '\\phpbb\\search\\fulltext_native', 'Expected native search backend');
    $config->set('fulltext_native_load_upd', 1);
    foreach ([SEARCH_WORDMATCH_TABLE, SEARCH_WORDLIST_TABLE, SEARCH_RESULTS_TABLE] as $table) {
        $db->sql_query('DELETE FROM ' . $table);
    }
    $search = new \phpbb\search\fulltext_native($error, $phpbb_root_path, $phpEx, $auth, $config, $db, $user, $phpbb_dispatcher);
    check_fixture(!$error, 'Native fulltext backend failed');
    // ACP indexing respects the forum's existing enable_indexing flag.
    $result = $db->sql_query('SELECT p.post_id,p.post_text,p.post_subject,p.poster_id,p.forum_id FROM ' . POSTS_TABLE . ' p JOIN ' . FORUMS_TABLE . ' f ON p.forum_id=f.forum_id WHERE f.enable_indexing=1 ORDER BY p.post_id');
    $posts = $db->sql_fetchrowset($result);
    $db->sql_freeresult($result);
    foreach ($posts as $post) {
        $search->index('post', $post['post_id'], $post['post_text'], $post['post_subject'], $post['poster_id'], $post['forum_id']);
    }
    $search->tidy();
    echo 'Native fulltext rebuilt for ' . count($posts) . ' posts' . PHP_EOL;
}
function activate_fixture_accounts($root, $ids, $groups) {
    global $db, $phpbb_container, $auth;
    $password = bin2hex(random_bytes(12));
    $hash = $phpbb_container->get('passwords.manager')->hash($password);
    $db->sql_transaction('begin');
    foreach ([1 => 'LabReader', 2 => 'LabModerator'] as $source => $name) {
        $id = (int) $ids['member'][$source];
        $row = one_row('SELECT username,user_type FROM ' . USERS_TABLE . ' WHERE user_id=' . $id);
        check_fixture($row['username'] === $name && (int) $row['user_type'] === USER_INACTIVE, 'Expected disabled migrated fixture account');
        $db->sql_query('DELETE FROM ' . USER_GROUP_TABLE . ' WHERE user_id=' . $id);
        foreach ($source === 2 ? ['REGISTERED', 'GLOBAL_MODERATORS'] : ['REGISTERED'] as $group) {
            $db->sql_query('INSERT INTO ' . USER_GROUP_TABLE . ' ' . $db->sql_build_array('INSERT', [
                'group_id' => $groups[$group], 'user_id' => $id, 'group_leader' => 0, 'user_pending' => 0,
            ]));
        }
        $db->sql_query('UPDATE ' . USERS_TABLE . ' SET ' . $db->sql_build_array('UPDATE', [
            'group_id' => $groups['REGISTERED'], 'user_type' => USER_NORMAL, 'user_inactive_reason' => 0,
            'user_inactive_time' => 0, 'user_password' => $hash, 'user_passchg' => time(), 'user_permissions' => '', 'user_perm_from' => 0,
        ]) . ' WHERE user_id=' . $id);
    }
    $db->sql_transaction('commit');
    $auth->acl_clear_prefetch();
    check_fixture(file_put_contents($root . '/test-password', $password, LOCK_EX) !== false, 'Could not save lab password');
    chmod($root . '/test-password', 0600);
}

$groups = native_groups(['GUESTS', 'REGISTERED', 'GLOBAL_MODERATORS', 'ADMINISTRATORS']);
$parent = one_row("SELECT forum_id FROM " . FORUMS_TABLE . " WHERE forum_name='Lab migrated section'");
$forum_ids = array_merge([(int) $parent['forum_id']], array_map('intval', array_values($ids['forum'])));
$author = one_row('SELECT username,user_type FROM ' . USERS_TABLE . ' WHERE user_id=' . (int) $ids['member'][3]);
check_fixture($author['username'] === 'LabAuthor' && (int) $author['user_type'] === USER_INACTIVE, 'Disabled unused migrated account changed');

if ($phase === 'rebuild') {
    foreach ($forum_ids as $forum_id) {
        $row = one_row('SELECT forum_password,forum_status FROM ' . FORUMS_TABLE . ' WHERE forum_id=' . $forum_id);
        check_fixture($row['forum_password'] !== '' && (int) $row['forum_status'] === ITEM_LOCKED, 'Imported forum password/lock hold absent');
    }
    if (!is_file($root . '/test-password')) {
        activate_fixture_accounts($root, $ids, $groups);
    } else {
        foreach ([1 => 'LabReader', 2 => 'LabModerator'] as $source => $name) {
            $row = one_row('SELECT username,user_type FROM ' . USERS_TABLE . ' WHERE user_id=' . (int) $ids['member'][$source]);
            check_fixture($row['username'] === $name && (int) $row['user_type'] === USER_NORMAL, 'Invalid activated test fixture');
        }
    }
    $config->set('posts_per_page', 2);
    $config->set('search_interval', 0);
    $config->set('search_anonymous_interval', 0);
    rebuild_counts($ids);
    rebuild_index();
    check_fixture(search_word_exists('amberlattice', $ids['post'][1]) && search_word_exists('indigolocker', $ids['post'][5]), 'Imported current posts missing from native index');
    foreach (['zebraverdict', 'cobaltwarning', 'quartzreport', 'violetnote', 'saffronrevision', 'onyxremoved', 'emberpending'] as $term) {
        check_fixture(!search_word_exists($term), 'Protected history entered search index');
    }
    echo 'Initial holds, disabled third account, calculated counters, current word matches, protected word exclusion; two synthetic accounts explicitly activated' . PHP_EOL;
} elseif ($phase === 'release') {
    // Deliberate operator fixture action. Do not copy source permissions or
    // infer a grant. Clear holds only on the three newly imported forums.
    check_fixture(is_file($root . '/test-password'), 'Run the held-board verification first');
    foreach ($forum_ids as $forum_id) {
        check_fixture(one_row('SELECT forum_password FROM ' . FORUMS_TABLE . ' WHERE forum_id=' . $forum_id)['forum_password'] !== '', 'Fixture already released');
    }
    $permissions = new auth_admin();
    $permissions->acl_delete('group', false, $forum_ids);
    $read = ['f_list' => ACL_YES, 'f_read' => ACL_YES, 'f_search' => ACL_YES];
    if (count_rows(ACL_OPTIONS_TABLE, "auth_option='f_list_topics'") > 0) { $read['f_list_topics'] = ACL_YES; }
    $post = $read + ['f_post' => ACL_YES, 'f_reply' => ACL_YES];
    foreach (['GUESTS', 'REGISTERED', 'GLOBAL_MODERATORS', 'ADMINISTRATORS'] as $name) {
        $group_id = $groups[$name];
        $permissions->acl_set('group', $forum_ids[0], $group_id, $read);
        $permissions->acl_set('group', (int) $ids['forum'][1], $group_id, $name === 'GUESTS' ? $read : $post);
    }
    foreach (['GLOBAL_MODERATORS', 'ADMINISTRATORS'] as $name) {
        $permissions->acl_set('group', (int) $ids['forum'][2], $groups[$name], $post);
    }
    $db->sql_query('UPDATE ' . FORUMS_TABLE . " SET forum_password='',forum_status=" . ITEM_UNLOCKED . ' WHERE ' . $db->sql_in_set('forum_id', $forum_ids));
    $auth->acl_clear_prefetch();
    echo 'Fixture ACLs explicitly assigned: public guest/member read, public member post/reply, staff-only private forum' . PHP_EOL;
} elseif ($phase === 'after-reply') {
    // Assert the native application updated counters and search before any
    // resynchronization, then reconcile using the native routines again.
    $topic = one_row('SELECT topic_posts_approved,topic_last_post_id FROM ' . TOPICS_TABLE . ' WHERE topic_id=' . (int) $ids['topic'][1]);
    $forum = one_row('SELECT forum_posts_approved FROM ' . FORUMS_TABLE . ' WHERE forum_id=' . (int) $ids['forum'][1]);
    check_fixture((int) $topic['topic_posts_approved'] === 4 && (int) $forum['forum_posts_approved'] === 5, 'Native reply did not maintain counters');
    $post = one_row('SELECT poster_id,post_text FROM ' . POSTS_TABLE . ' WHERE post_id=' . (int) $topic['topic_last_post_id']);
    check_fixture((int) $post['poster_id'] === (int) $ids['member'][1] && str_contains($post['post_text'], 'nativereplycheck'), 'Native reply attribution/content changed');
    check_fixture(search_word_exists('nativereplycheck', $topic['topic_last_post_id']), 'Native reply did not update search index');
    rebuild_counts($ids, true);
    echo 'Native post, updated public topic/forum counters and incremental search match verified' . PHP_EOL;
} else {
    throw new RuntimeException('Expected rebuild, release or after-reply');
}
$cache->purge();
echo 'Completed native fixture phase: ' . $phase . PHP_EOL;
