<?php
// Emit only the selected stock table definitions and seed rows from a local
// MyBB installer. The Ruby QA harness executes these against its own prefix.
$root = realpath($argv[1]);
require $root.'/install/resources/mysql_db_tables.php';
require $root.'/install/resources/mysql_db_inserts.php';
$result = [];
foreach ($tables as $sql) {
    if (preg_match('/^CREATE TABLE mybb_help(?:docs|sections) /', $sql)) $result[] = str_replace('ENGINE=MyISAM', 'ENGINE=InnoDB', $sql);
}
foreach ($inserts as $sql) {
    if (preg_match('/^INSERT INTO mybb_help(?:docs|sections) /', $sql)) $result[] = $sql;
}
echo json_encode($result, JSON_THROW_ON_ERROR);
