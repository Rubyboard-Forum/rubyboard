<?php
// Generate source quote nodes with the actual phpBB definition and s9e
// parser. The fixture never starts the application or connects to a board.
declare(strict_types=1);

$root = rtrim($argv[1], '/');
require $root . '/vendor/autoload.php';
spl_autoload_register(function ($class) use ($root) {
    if (str_starts_with($class, 'phpbb\\')) {
        $file = $root . '/' . str_replace('\\', '/', $class) . '.php';
        if (is_file($file)) {
            require $file;
        }
    }
});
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
foreach (['quote', 'code'] as $name) {
    $formatter->BBCodes->addCustom($defaults[$name], new s9e\TextFormatter\Configurator\Items\UnsafeTemplate($templates[$name]));
}
$formatter->tags['QUOTE']->nestingLimit = PHP_INT_MAX;
$formatter->rendering->engine = 'PHP';
$objects = $formatter->finalize();
$body = json_decode(stream_get_contents(STDIN), true, 512, JSON_THROW_ON_ERROR);
echo json_encode($objects['parser']->parse($body), JSON_THROW_ON_ERROR);
