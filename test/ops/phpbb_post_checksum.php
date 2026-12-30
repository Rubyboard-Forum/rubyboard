<?php
// Pure stock PHP request/decoder test harness. No application or DB boot.
define('IN_PHPBB', true);
define('STRIP', false);
$root = rtrim($argv[1], '/');
$engine = $argv[2];
$phpbb_root_path = $root . '/';
$phpEx = 'php';
$table_prefix = 'fixture_';
require $root . '/includes/constants.php';
if (is_file($root . '/vendor/autoload.php')) {
    require $root . '/vendor/autoload.php';
}
require $root . '/includes/functions.php';
require $root . '/includes/functions_content.php';
require $root . '/includes/utf/utf_tools.php';
if ($engine === 'phpbb30' && PHP_MAJOR_VERSION >= 8) {
    // phpBB 3.0 invoked these methods statically before PHP 8 made the
    // declaration mandatory. The fixture changes only their declarations.
    $source = file_get_contents($root . '/includes/utf/utf_normalizer.php');
    $source = preg_replace('/^\tfunction /m', "\tstatic function ", $source);
    $copy = tempnam(sys_get_temp_dir(), 'phpbb-checksum-fixture-');
    file_put_contents($copy, $source);
    require $copy;
    unlink($copy);
}
class ChecksumFixtureDispatcher {
    function trigger_event($name, $values) { return $values; }
}
class ChecksumFixtureContainer {
    function get($name) { return new \phpbb\textformatter\s9e\utils; }
}
$phpbb_dispatcher = new ChecksumFixtureDispatcher;
$phpbb_container = new ChecksumFixtureContainer;
$config = [];
if ($engine !== 'phpbb30') {
    require_once $root . '/phpbb/request/type_cast_helper_interface.php';
    require_once $root . '/phpbb/request/type_cast_helper.php';
}
if (in_array($engine, ['phpbb32', 'phpbb33'], true)) {
    require_once $root . '/phpbb/textformatter/utils_interface.php';
    require_once $root . '/phpbb/textformatter/s9e/utils.php';
}
function parser_input($message) {
    global $engine;
    $result = '';
    if ($engine === 'phpbb30') {
        set_var($result, $message, 'string', true);
        $result = utf8_normalize_nfc($result);
    } else {
        $helper = new \phpbb\request\type_cast_helper;
        $helper->set_var($result, $message, 'string', true);
        if ($engine === 'phpbb31') {
            $result = utf8_normalize_nfc($result);
        }
    }
    return $result;
}
$rows = json_decode(stream_get_contents(STDIN), true, 512, JSON_THROW_ON_ERROR);
$result = [];
foreach ($rows as $row) {
    // Stock decode_message produces escaped edit-textarea content. Browsers
    // unescape once when the unchanged textarea is submitted.
    $stored = $row['stored'];
    decode_message($stored, $row['uid']);
    $edit = html_entity_decode($stored, ENT_QUOTES | ENT_HTML5, 'UTF-8');
    $result[] = ['checksum' => md5(parser_input($edit)), 'edit' => $edit,
        'submitted' => md5(parser_input($row['submitted']))];
}
echo json_encode($result, JSON_THROW_ON_ERROR);
