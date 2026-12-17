#!/usr/bin/env node
import fs from 'node:fs';
import path from 'node:path';
import { execSync } from 'node:child_process';

const root = path.resolve(import.meta.dirname, '..');
const args = process.argv.slice(2);
const shouldCommit = args.includes('--commit');
const shouldTag = args.includes('--tag');
const targetArg = args.find((a) => !a.startsWith('-'));

const pubspecPath = path.join(root, 'pubspec.yaml');
const pubspec = fs.readFileSync(pubspecPath, 'utf8');

const versionLineMatch = pubspec.match(/^version:\s*([^\s#]+)/m);
if (!versionLineMatch) {
	console.error('Could not find "version:" in pubspec.yaml');
	process.exit(1);
}

const rawCurrent = versionLineMatch[1].replace(/['"]/g, '');
const [currentSemver, buildPart] = rawCurrent.split('+');
const currentBuild = buildPart ? Number(buildPart) : 0;

function computeNextVersion(curr, arg) {
	if (!arg) {
		console.error(`Current version: ${rawCurrent}`);
		console.error('Usage: node scripts/bump-version.mjs <x.y.z | patch | minor | major> [--commit] [--tag]');
		process.exit(1);
	}
	if (/^\d+\.\d+\.\d+(-[0-9A-Za-z.-]+)?(\+\d+)?$/.test(arg)) {
		return arg;
	}
	const match = curr.match(/^(\d+)\.(\d+)\.(\d+)/);
	if (!match) {
		console.error(`Cannot parse current version "${curr}"`);
		process.exit(1);
	}
	let [, maj, min, pat] = match.map(Number);
	if (arg === 'patch') pat += 1;
	else if (arg === 'minor') {
		min += 1;
		pat = 0;
	} else if (arg === 'major') {
		maj += 1;
		min = 0;
		pat = 0;
	} else {
		console.error(`Invalid version argument "${arg}". Expected x.y.z, patch, minor, or major.`);
		process.exit(1);
	}
	return `${maj}.${min}.${pat}`;
}

const computed = computeNextVersion(currentSemver, targetArg);
const nextSemver = computed.includes('+') ? computed.split('+')[0] : computed;
const nextBuild = computed.includes('+') ? computed.split('+')[1] : String(currentBuild + 1);
const nextFull = `${nextSemver}+${nextBuild}`;

const updatedPubspec = pubspec.replace(/^(version:\s*)[^\s#]+/m, `$1${nextFull}`);
fs.writeFileSync(pubspecPath, updatedPubspec);

console.log(`Version updated: ${rawCurrent} -> ${nextFull}`);
console.log('Updated: pubspec.yaml');

if (shouldCommit) {
	execSync(
		`git add pubspec.yaml && git commit -m "chore(release): bump version to ${nextSemver}"`,
		{ cwd: root, stdio: 'inherit' }
	);
}

if (shouldTag) {
	execSync(`git tag -a "v${nextSemver}" -m "Release v${nextSemver}"`, {
		cwd: root,
		stdio: 'inherit'
	});
	console.log(`Created git tag: v${nextSemver}`);
}
