"""The app has two targets in one project: Madeira (the JIT engine) and MadeiraAppStore (the web
engine, docs/WEB_ENGINE.md), which share most of their sources. A check of Madeira's own code or
project reads them through these, as that target has them."""
import re

MACRO = 'MADEIRA_WEB_ENGINE'


def main_source(text):
    """A source file as the target Madeira compiles it: without what `#if MADEIRA_WEB_ENGINE` adds."""
    out, stack = [], []  # (stack: is it ours, does it hold)
    for line in text.split('\n'):
        s = line.strip()
        if s in (f'#if {MACRO}', f'#if !{MACRO}'):
            stack.append([True, s != f'#if {MACRO}'])
            continue
        if re.match(r'#\s*if', s):
            stack.append([False, True])
        elif re.match(r'#\s*else\b', s) and stack and stack[-1][0]:
            stack[-1][1] = not stack[-1][1]
            continue
        elif re.match(r'#\s*endif', s) and stack and stack.pop()[0]:
            continue
        if all(holds for _, holds in stack):
            out.append(line)
    return '\n'.join(out)


def main_project(text):
    """project.pbxproj without what only the target MadeiraAppStore has."""
    objects = {m[1]: m[0] for m in re.finditer(r'^\t\t(\w+)(?: /\*[^\n]*?\*/)? = \{(?:[^\n]*\};\n|\n.*?^\t\t\};\n)', text, re.S | re.M)}
    ids = lambda key, names: [i for name in names for i in re.findall(r'^\t\t\t\t(\w+)', (re.search(rf'\t{key} = \((.*?)\t\t\t\);', objects.get(name, ''), re.S) or [''] * 2)[1], re.M)]
    target = [i for i, body in objects.items() if 'isa = PBXNativeTarget' in body and '\t\t\tname = MadeiraAppStore;' in body]
    gone = set(target)
    phases = ids('buildPhases', target)
    gone.update(phases, ids('files', phases))
    lists = [m[1] for i in target for m in re.finditer(r'(?:buildConfigurationList|productReference) = (\w+)', objects[i])]
    gone.update(lists, ids('buildConfigurations', lists))
    groups = [i for i, body in objects.items() if 'isa = PBXGroup' in body and re.search(r'\t(?:name|path) = (?:MadeiraAppStore|Engine);', body)]
    gone.update(groups, ids('children', groups))
    for i in gone:
        text = text.replace(objects.get(i, '\0'), '')
    for i in gone:
        text = re.sub(rf'^\t\t\t\t{i}(?: /\*[^\n]*?\*/)?,\n', '', text, flags=re.M)
    return text
