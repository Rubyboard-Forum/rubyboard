<?php
// Run only with synthetic SMF attachment metadata. The stock BBC and
// attachment context code are loaded from the explicitly chosen release.
if (getenv('DISPOSABLE_TEST') !== 'yes' || $argc !== 2) {
    fwrite(STDERR, "Use a local disposable SMF release and test fixture\n");
    exit(2);
}
define('SMF', 1);
define('WIRELESS', false);
ini_set('display_errors', 'stderr');
$root = realpath($argv[1]);
$sourcedir = $root . '/Sources';
$input = json_decode(stream_get_contents(STDIN), true, flags: JSON_THROW_ON_ERROR);
$board = $input['board'];
$scripturl = 'http://127.0.0.1/index.php';
$context = ['utf8' => true, 'character_set' => 'UTF-8'];
$modSettings = ['enableBBC' => 1, 'attachmentEnable' => 1, 'autoLinkUrls' => 0,
    'attachmentShowImages' => 1, 'attachmentThumbnails' => 0, 'postmod_active' => 1];
$smcFunc = ['htmlspecialchars' => 'htmlspecialchars', 'strlen' => 'mb_strlen', 'substr' => 'mb_substr',
    'strtolower' => 'mb_strtolower', 'strpos' => 'mb_strpos', 'json_encode' => 'json_encode'];
$user_info = ['id' => 0, 'language' => 'english', 'time_offset' => 0, 'time_format' => '%Y'];
$txt = ['lang_character_set' => 'UTF-8', 'lang_locale' => 'en_US', 'kilobyte' => 'KB', 'megabyte' => 'MB',
    'code' => 'Code', 'code_select' => 'Select', 'code_shrink' => 'Shrink', 'code_expand' => 'Expand',
    'quote' => 'Quote', 'quote_from' => 'Quote from', 'search_on' => 'on',
    'attachments_not_allowed_to_see' => 'Fixture access denied'];
$cache_enable = 0;
$_SESSION = [];
$_REQUEST = [];

// Supply the current reader's synthetic board grant and the actual rows
// that the stock display query would preload. No network or DB updates.
function boardsAllowedTo($permission) {
    global $input;
    return $input['allowed'] ? [$input['board']] : [];
}
function allowedTo($permission) { return false; }
function loadLanguage($name) { }

require $sourcedir . '/Subs.php';
if ($input['engine'] === 'smf21')
    require $sourcedir . '/Subs-Attachments.php';
foreach ($input['attachments'] as $attachment) {
    $context['loaded_attachments'][$attachment['id_msg']][$attachment['id_attach']] = $attachment;
}
echo parse_bbc($input['body'], false);
