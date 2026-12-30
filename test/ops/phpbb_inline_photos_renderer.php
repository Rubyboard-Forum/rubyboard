<?php
// Offline fixture harness: run the selected stock formatter and attachment
// placement function without serving a board or contacting another service.
declare(strict_types=1);

define('IN_PHPBB', true);
$root = rtrim($argv[1], '/');
$engine = $argv[2];
$modern = in_array($engine, ['phpbb32', 'phpbb33'], true);
$phpbb_root_path = $root . '/';
$phpEx = 'php';
$table_prefix = 'fixture_';
$_SID = '';
$_EXTRA_URL = [];

if ($modern) {
    require $root . '/vendor/autoload.php';
    spl_autoload_register(function ($class) use ($root) {
        if (str_starts_with($class, 'phpbb\\')) {
            $file = $root . '/' . str_replace('\\', '/', $class) . '.php';
            if (is_file($file)) {
                require $file;
            }
        }
    });
}
require $root . '/includes/constants.php';
require $root . '/includes/functions.php';
require $root . '/includes/utf/utf_tools.php';

if ($modern) {
    require $root . '/includes/functions_content.php';
    // Use the native definition and the actual prosilver attachment
    // template produced by phpBB's s9e factory, without unrelated plugins.
    $reflection = new ReflectionClass('phpbb\\textformatter\\s9e\\factory');
    $factory = $reflection->newInstanceWithoutConstructor();
    $extract = $reflection->getMethod('extract_templates');
    $extract->setAccessible(true);
    $templates = $extract->invoke($factory, file_get_contents($root . '/styles/prosilver/template/bbcode.html'));
    $defaults = $reflection->getDefaultProperties()['default_definitions'];
    $formatter = new s9e\TextFormatter\Configurator;
    $formatter->rootRules->enableAutoLineBreaks();
    $formatter->templateNormalizer->remove('RemoveComments');
    $formatter->templateNormalizer->add('TransposeComments');
    $formatter->rendering->engine = 'PHP';
    $formatter->BBCodes->addCustom($defaults['attachment'], new s9e\TextFormatter\Configurator\Items\UnsafeTemplate($templates['attachment']));
    $objects = $formatter->finalize();
} else {
    // PHP 8 removed PHP 4-style constructors used by these releases. Add
    // the constructor spelling in a disposable copy, leaving implementation
    // and all source files untouched.
    $source = file_get_contents($root . '/includes/functions_content.php');
    $source = str_replace("function bitfield(\$bitfield = '')", "function __construct(\$bitfield = '')", $source);
    $copy = tempnam(sys_get_temp_dir(), 'phpbb-inline-fixture-');
    file_put_contents($copy, $source);
    require $copy;
    unlink($copy);
    require $root . '/includes/bbcode.php';
    require $root . '/includes/message_parser.php';
    $templates = [];
    $template_source = file_get_contents($root . '/styles/prosilver/template/bbcode.html');
    foreach (['inline_attachment_open', 'inline_attachment_close'] as $name) {
        preg_match('#<!-- BEGIN ' . $name . ' -->(.*?)<!-- END ' . $name . ' -->#s', $template_source, $match);
        $templates[$name] = trim($match[1]);
    }
}

class InlineFixtureUser {
    public $lang = ['IMAGE' => 'Image', 'VIEWED_COUNT_NONE' => 'Viewed', 'DOWNLOAD_COUNT_NONE' => 'Downloaded', 'MISSING_INLINE_ATTACHMENT' => 'Missing %s'];
    function img($name, $value) { return ''; }
    function optionget($name) { return true; }
    function lang($name, ...$args) { return $name; }
}
class InlineFixtureDispatcher {
    function trigger_event($name, $values) { return $values; }
}
class InlineFixtureTemplate {
    public $filename = [];
    private $file = [];
    function set_filenames($names) { $this->filename = $names; }
    function destroy_block_vars($name) { $this->file = []; }
    function assign_block_vars($name, $row) { $this->file = $row; }
    function assign_display($name) {
        // The stock function chooses S_IMAGE and the actual download URL.
        // Return a compact fixture representation of those template values.
        $image = !empty($this->file['S_IMAGE']);
        $url = $image ? $this->file['U_INLINE_LINK'] : $this->file['U_DOWNLOAD_LINK'];
        return ($image ? '<image ' : '<file ') . 'href="' . htmlspecialchars($url, ENT_QUOTES, 'UTF-8') . '"/>';
    }
}
$user = new InlineFixtureUser();
$phpbb_dispatcher = new InlineFixtureDispatcher();
$template = new InlineFixtureTemplate();
$config = ['display_order' => 0, 'upload_path' => 'files', 'upload_icons_path' => '', 'img_display_inlined' => 1,
    'img_link_width' => 0, 'img_link_height' => 0, 'allow_nocensors' => 1];
$extensions = [];
foreach (['jpg', 'png', 'txt'] as $extension) {
    $extensions['_allowed_'][$extension] = true;
    $extensions[$extension] = ['display_cat' => $extension === 'txt' ? ATTACHMENT_CATEGORY_NONE : ATTACHMENT_CATEGORY_IMAGE, 'upload_icon' => ''];
}

$request = json_decode(stream_get_contents(STDIN), true, 512, JSON_THROW_ON_ERROR);
if ($request['operation'] === 'parse') {
    if ($modern) {
        $message = $objects['parser']->parse($request['body']);
    } else {
        $parser = new bbcode_firstpass();
        $parser->parsed_items = ['attachment' => 0];
        $parser->bbcode_uid = $request['uid'];
        $message = preg_replace_callback('#\[attachment=([0-9]+)\](.*?)\[/attachment\]#uis', function ($match) use ($parser) {
            return $parser->bbcode_attachment($match[1], $match[2]);
        }, htmlspecialchars($request['body'], ENT_QUOTES, 'UTF-8'));
    }
    echo json_encode(['body' => $message], JSON_THROW_ON_ERROR);
    exit;
}

$message = $request['body'];
if ($modern) {
    $message = $objects['renderer']->render($message);
} else {
    $bbcode = new bbcode();
    $bbcode->bbcode_template = $templates;
    $bbcode->template_filename = $root . '/styles/prosilver/template/bbcode.html';
    $bbcode->template_bitfield = new bitfield('AAg=');
    $bbcode->bbcode_second_pass($message, $request['uid'], $request['bitfield']);
    $message = bbcode_nl2br($message);
}
$formatter_output = $message;
$attachments = $request['attachments'];
$config['display_order'] = $request['display_order'];
$views = [];
parse_attachments(1, $message, $attachments, $views);
echo json_encode(['formatter' => $formatter_output, 'rendered' => $message, 'remaining' => array_values($attachments), 'views' => $views], JSON_THROW_ON_ERROR);
