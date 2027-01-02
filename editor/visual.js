import "./photos.js";
import "./quotes.js";
import { Schema, DOMParser as ModelParser } from "prosemirror-model";
import { EditorState, TextSelection } from "prosemirror-state";
import { EditorView } from "prosemirror-view";
import { baseKeymap, chainCommands, exitCode, lift, setBlockType, toggleMark, wrapIn } from "prosemirror-commands";
import { wrapInList, splitListItem, liftListItem } from "prosemirror-schema-list";
import { history, undo, redo } from "prosemirror-history";
import { keymap } from "prosemirror-keymap";

const block = (tag, content, extra = {}) => ({
  content, group: "block", parseDOM: [{ tag }], toDOM: () => [tag, 0], ...extra
});
const mark = tag => ({ parseDOM: [{ tag }], toDOM: () => [tag, 0] });
const schema = new Schema({
  nodes: {
    doc: { content: "block+" },
    paragraph: block("p", "inline*"),
    text: { group: "inline" },
    photo: {
      group: "block", atom: true, selectable: false, attrs: {token: {}},
      parseDOM: [{tag: "figure[data-photo]", getAttrs: el => ({token: el.dataset.photo})}],
      toDOM: node => ["figure", {"data-photo":node.attrs.token},node.attrs.token]
    },
    smiley: {
      inline: true, group: "inline", atom: true, selectable: false,
      attrs: { token: {}, label: {}, icon: {} },
      parseDOM: [{tag: "span.smiley", getAttrs: el => ({
        token: el.title, label: el.getAttribute("aria-label"), icon: el.className
      })}],
      toDOM: node => ["span", { class: node.attrs.icon, title: node.attrs.token,
        role: "img", "aria-label": node.attrs.label, contenteditable: "false" }]
    },
    heading: block("h3", "inline*", {
      attrs: { level: {default: 1} },
      parseDOM: [1,2,3].map(level => ({tag: "h" + (level + 2), attrs:{level}})),
      toDOM: node => ["h" + (node.attrs.level + 2), 0]
    }),
    quote: block("blockquote", "block+", {
      defining: true, attrs: {author: { default: "" }},
      parseDOM: [{tag:"blockquote", getAttrs: el => ({author:el.dataset.author || ""})}],
      toDOM: node => ["blockquote", {"data-author": node.attrs.author}, 0]
    }),
    codeblock: block("pre", "text*", {
      code: true, marks: "", defining: true, attrs:{lang:{default:""}},
      parseDOM:[{tag:"pre", preserveWhitespace:"full", getAttrs: el => ({lang:el.title})}],
      toDOM: () => ["pre", ["code", 0]]
    }),
    bullets: block("ul", "item+"),
    numbers: block("ol", "item+"),
    item: { content: "paragraph block*", defining: true, parseDOM: [{tag:"li"}], toDOM: () => ["li", 0] }
  },
  marks: {
    spoiler: {attrs:{label:{default:""}}, parseDOM:[{tag:"span.concealed",getAttrs: el=>({label:el.title})}],
      toDOM: m=>["span",{class:"concealed",title:m.attrs.label || "Spoiler"},0]},
    bold: mark("strong"), italic: mark("em"), strike: mark("s"), underline: mark("u"),
    link: {attrs:{href:{}}, inclusive:false, excludes:"_", parseDOM:[{tag:"a[href]",getAttrs:el=>({href:el.getAttribute("href")})}],
      toDOM: m=>["span",{class:"visual-link",title:m.attrs.href},0]},
    code: {...mark("code"), code:true, excludes:"_"}
  }
});
const {nodes, marks} = schema;

// Only parse HTML produced by the board's renderer. Clipboard and drag input
// never take this path. Preserve the textarea verbatim until the first edit.
function read(fragment, bb, photoFor) {
  const box = document.createElement("div");
  box.append(fragment.cloneNode(true));
  for (const cite of box.querySelectorAll("blockquote > cite")) {
    cite.parentElement.dataset.author = cite.textContent;
    cite.remove();
  }
  for (const details of box.querySelectorAll("details")) {
    if (details.querySelector("blockquote, pre, ul, ol, details") || details.textContent.includes("\n"))
      throw Error("Use Source to edit multi-line or nested spoilers.");
    const span = document.createElement("span");
    span.className = "concealed";
    span.title = details.firstElementChild.textContent;
    details.firstElementChild.remove();
    span.append(...details.childNodes);
    details.replaceWith(span);
  }
  // RubyBoard uses literal line breaks between inline runs.
  for (const parent of [box, ...box.querySelectorAll("blockquote")]) {
    const groups = document.createDocumentFragment();
    let line;
    function next() { line = document.createElement("p"); groups.append(line); }
    const children = [...parent.childNodes];
    const isBlock = el => el?.nodeType === 1 && el.matches("blockquote,pre,ul,ol,h3,h4,h5");
    for (const [index,child] of children.entries()) {
      if (isBlock(child)) {
        groups.append(child);
        line = null;
      } else if (child.nodeType === 3) {
        // The block itself supplies its boundary newline on serialization.
        let text = child.data;
        if (bb && isBlock(children[index-1])) text = text.replace(/^\n/,"");
        if (!text) continue;
        if (isBlock(children[index+1])) text = text.replace(/\n$/,"");
        if (!text && line) continue;
        text.split("\n").forEach((part, i) => {
          if (i || !line) next();
          if (part) line.append(part);
        });
      } else {
        if (!line) next();
        line.append(child);
      }
    }
    parent.replaceChildren(groups);
  }
  for (const paragraph of box.querySelectorAll(":scope > p")) {
    if (paragraph.childElementCount || !photoFor(paragraph.textContent)) continue;
    const figure = document.createElement("figure");
    figure.dataset.photo = paragraph.textContent;
    paragraph.replaceWith(figure);
  }
  return ModelParser.fromSchema(schema).parse(box, {preserveWhitespace:"full"});
}

const delimiters = {bold:["**","b"], italic:["*","i"], strike:["~~","s"], underline:["_","u"], spoiler:["||","spoiler"], code:["`","code"]};
function marker(m, bb, closing) {
  if (m.type === marks.link) {
    if (bb) return closing ? "[/url]" : "[url=" + m.attrs.href + "]";
    return closing ? "](" + m.attrs.href + ")" : "[";
  }
  const [md, name] = delimiters[m.type.name];
  if (!bb) return md;
  const label = m.attrs.label;
  const option = label && label !== "Spoiler" ? "=" + label : "";
  return closing ? "[/" + name + "]" : "[" + name + option + "]";
}
function inline(node, bb, literal = false) {
  // Bare video addresses must survive Markdown escaping (notably "_" in IDs).
  if (!literal && node.childCount === 1 && node.firstChild.isText && !node.firstChild.marks.length &&
      /^https:\/\/(?:youtu\.be|(?:(?:www|m)\.)?youtube\.com)\/[^\s<>\[\]\\]+$/i.test(node.textContent)) return node.textContent;
  let result = "", active = [];
  function change(next) {
    let n=0;
    while (n < active.length && n < next.length && active[n].eq(next[n])) n++;
    while (active.length > n) result += marker(active.pop(), bb, true);
    for (const m of next.slice(n)) {
      result += marker(m, bb, false);
      active.push(m);
    }
  }
  node.forEach(child => {
    change(literal ? [] : child.marks);
    if (child.type === nodes.smiley) { result += child.attrs.token; return; }
    if (!child.isText) throw Error("Use Source to edit nested blocks.");
    let text = child.text;
    if (!literal && !child.marks.some(m => m.type === marks.code || m.type === marks.link)) {
      if (bb) text = text.replace(/[\\[]/g, "\\$&");
      else text = text.replace(/[\\`*_[\]~|]/g, "\\$&");
    }
    result += text;
  });
  change([]);
  return result;
}
function write(doc, bb) {
  const lines = [];
  doc.forEach(block => {
    const {author, lang, level} = block.attrs;
    switch (block.type) {
      case nodes.paragraph: lines.push(inline(block, bb)); break;
      case nodes.photo: lines.push(block.attrs.token); break;
      case nodes.heading: lines.push("#".repeat(level) + " " + inline(block, bb)); break;
      case nodes.quote:
        if (bb) lines.push("[quote" + (author ? "=" + author : "") + "]" + write(block, bb) + "[/quote]");
        else block.forEach(line => lines.push("> " + inline(line, false, true)));
        break;
      case nodes.codeblock:
        lines.push(bb ? "[code" + (lang ? "=" + lang : "") + "]" + block.textContent + "[/code]" :
          "```" + lang + "\n" + block.textContent + "\n```");
        break;
      case nodes.numbers: case nodes.bullets: {
        const ordered = block.type === nodes.numbers;
        const items = [];
        block.forEach((item, _, i) => items.push((bb ? "[*]" : ordered ? (i + 1) + ". " : "- ") + write(item, bb)));
        lines.push(bb ? (ordered ? "[list=1]" : "[list]") + items.join("") + "[/list]" : items.join("\n"));
      }
    }
  });
  return lines.join("\n");
}

function inside(state, types) {
  const pos = state.selection.$from;
  for (let d=pos.depth;d>0;d--) if (types.includes(pos.node(d).type)) return true;
  return false;
}

// A photo in the document carries only its marker. URLs always come
// from attachments in this form, never pasted HTML or user-written text.
function photoView(node, lookup) {
  const figure = document.createElement("figure");
  figure.className = "editor-photo";
  figure.contentEditable = "false";
  figure.dataset.photo = node.attrs.token;
  const item = lookup(node.attrs.token);
  if (item?.src) {
    const img = document.createElement("img");
    img.src = item.src;
    img.alt = item.alt;
    img.draggable = false;
    figure.append(img);
  }
  const caption = document.createElement("figcaption");
  caption.textContent = item?.alt || node.attrs.token;
  figure.append(caption);
  return {dom: figure};
}

function quoteView(node, view, getPos, messages) {
  const quote = document.createElement("blockquote");
  quote.dataset.author = node.attrs.author;
  const text = document.createElement("div");
  const button = document.createElement("button");
  button.type = "button";
  button.contentEditable = "false";
  button.className = "remove-quote";
  button.textContent = "×";
  button.title = messages.remove_quote;
  button.setAttribute("aria-label", messages.remove_quote);
  button.onclick = () => {
    const from = getPos();
    if (from == null) return;
    const block = view.state.doc.nodeAt(from);
    if (block?.type !== nodes.quote) return;
    view.dispatch(view.state.tr.delete(from, from + block.nodeSize).scrollIntoView());
    view.focus();
  };
  quote.append(button, text);
  return {dom: quote, contentDOM: text, stopEvent: e => button.contains(e.target)};
}

// Work with top-level blocks. Splitting a sentence keeps its marks and
// avoids putting a picture inside a link, code sample or quoted reply.
function placePhoto(view, token, action) {
  const {doc, selection, tr} = view.state;
  const blocks = [];
  doc.forEach(block => blocks.push(block));
  const index = blocks.findIndex(block => block.type === nodes.photo && block.attrs.token === token);
  if (index < 0 && action !== "insert") return false;
  const cursor = selection.$from;
  let dest = cursor.index(0);
  if (index >= 0) {
    blocks.splice(index, 1);
    if (dest > index) dest--;
  }
  if (action === "unplace") {
    dest = index;
  } else {
    if (action === "insert") {
      const current = blocks[dest];
      if (current?.type === nodes.paragraph && cursor.depth === 1) {
        const offset = cursor.parentOffset;
        if (!current.content.size) blocks.splice(dest, 1);
        else if (offset >= current.content.size) dest++;
        else if (offset) {
          blocks.splice(dest, 1, current.cut(0, offset), current.cut(offset));
          dest++;
        }
      } else if (current) dest++;
    } else {
      dest = Math.max(0, Math.min(blocks.length, index + (action === "up" ? -1 : 1)));
    }
    blocks.splice(dest, 0, nodes.photo.create({token}));
    dest++;
  }
  if (!blocks.length || blocks.at(-1).type === nodes.photo) blocks.push(nodes.paragraph.create());
  const anchor = blocks.slice(0, dest).reduce((sum, block) => sum + block.nodeSize, 0);
  tr.replaceWith(0, doc.content.size, blocks);
  view.dispatch(tr.setSelection(TextSelection.near(tr.doc.resolve(anchor))).scrollIntoView());
  return view.state.doc === tr.doc;
}

window.RubyBoardEditor = function(host, fragment, mode, onChange, onLink, warn, messages, photoFor = () => null) {
  const bb = mode === "bbcode";
  const doc = read(fragment, bb, photoFor);
  const form = host.closest("form");
  const shortcuts = new Map([...form.querySelectorAll("[data-smiley]")].map(b => [b.dataset.smiley,b]));
  const aliases = JSON.parse(form.querySelector(".smiley-picker").dataset.aliases);
  for (const [token, original] of Object.entries(aliases)) shortcuts.set(token,shortcuts.get(original));
  function face(button, token = button.dataset.smiley) {
    return nodes.smiley.create({token,label:button.getAttribute("aria-label"),icon:button.firstElementChild.className});
  }
  // Reject unsupported combinations before editing can flatten a block.
  function compatible(doc) {
    let valid = true;
    doc.descendants((node, pos, parent) => {
      if (node.type === nodes.photo && parent.type !== nodes.doc) valid = false;
      if (bb) return;
      if (parent.type === nodes.quote && node.type !== nodes.paragraph) valid = false;
      if (node.type === nodes.item && node.childCount !== 1) valid = false;
      if (node.type === nodes.codeblock && /^```[ \t]*$/m.test(node.textContent)) valid = false;
      if (node.isText && marks.code.isInSet(node.marks) && node.text.includes("`")) valid = false;
      if (node.isText && marks.link.isInSet(node.marks) && /[\[\]]/.test(node.text)) valid = false;
    });
    return valid;
  }
  if (!compatible(doc)) throw Error("Use Source to edit this combination of formats.");
  const keys = {
    ...(bb ? {"Mod-u": toggleMark(marks.underline)} : {}),
    "Mod-b": toggleMark(marks.bold), "Mod-i": toggleMark(marks.italic),
    "Mod-k": () => {onLink();return true;}, "Mod-z": undo, "Mod-y": redo, "Shift-Mod-z": redo,
    "Mod-Enter":exitCode, Enter:chainCommands(splitListItem(nodes.item), baseKeymap.Enter),
    "Shift-Enter":baseKeymap.Enter
  };
  const state = EditorState.create({doc,plugins:[history(),keymap(keys),keymap(baseKeymap)]});
  const view = new EditorView(host, {
    nodeViews: {
      photo: node => photoView(node, photoFor),
      quote: (node, view, getPos) => quoteView(node, view, getPos, messages)
    },
    state, attributes: {role:"textbox","aria-label":form.elements.body.labels[0].textContent.trim(),
      "aria-multiline":"true",class:"body"},
    handleTextInput(view, from, to, text) {
      // Wait for a space so :) can become :)) before choosing an icon.
      if (text !== " " || from !== to) return false;
      const pos = view.state.selection.$from;
      const previous = pos.nodeBefore;
      if (!previous?.isText || pos.parent.type.spec.code || marks.code.isInSet(previous.marks) ||
          marks.link.isInSet(previous.marks)) return false;
      const token = previous.text.match(/(?:^|\s)(\S+)$/)?.[1];
      const button = shortcuts.get(token);
      if (!button) return false;
      const tr = view.state.tr.replaceWith(from-token.length,to,face(button,token).mark(previous.marks));
      view.dispatch(tr.insertText(" ").scrollIntoView());
      return true;
    },
    handleDOMEvents:{paste(view, event) {
      if (!event.clipboardData) return false;
      event.preventDefault();
      const text = event.clipboardData?.getData("text/plain");
      if (text) view.pasteText(text);
      return true;
    },
    drop(_view,event){event.preventDefault();return true;}},
    dispatchTransaction(tr) {
      const updated = view.state.apply(tr);
      if (tr.docChanged) {
        if (!compatible(updated.doc)) {
          warn(messages.visual_format_combination);
          return;
        }
        const source = updated.doc.textBetween(0, updated.doc.content.size, "", node => node.attrs.token || "").trim() ?
          write(updated.doc, bb) : "";
        if (!onChange(source)) return;
      }
      view.updateState(updated);
      const {selection,storedMarks} = updated;
      const active = storedMarks || selection.$from.marks();
      for (const btn of form.querySelectorAll("[data-tool]")) {
        const key = btn.dataset.tool;
        const groups = {list:nodes.bullets,numbers:nodes.numbers,heading:nodes.heading,quote:nodes.quote};
        if (groups[key]) btn.setAttribute("aria-pressed", String(inside(updated, [groups[key]])));
        const type = marks[key];
        if (!type) continue;
        const pressed = selection.empty ? type.isInSet(active) : updated.doc.rangeHasMark(selection.from, selection.to, type);
        btn.setAttribute("aria-pressed", String(!!pressed));
      }
    }
  });
  function act(command) {
    if (!command(view.state,view.dispatch,view)) warn(messages.visual_format_unavailable);
    view.focus();
  }
  return {
    destroy: () => view.destroy(),
    focus: () => view.focus(),
    selectedRange() {
      const {doc,selection} = view.state;
      return {text:doc.textBetween(selection.from,selection.to,"\n"),
        fraction:selection.from / Math.max(1,doc.content.size)};
    },
    selectRange(selection) {
      if (!selection.text) return;
      const {doc} = view.state;
      const candidates = [];
      doc.descendants((node,pos) => {
        if (!node.isTextblock) return;
        const value = node.textBetween(0,node.content.size,"\n","\ufffc");
        let index = value.indexOf(selection.text);
        while (index >= 0) {
          candidates.push(pos + 1 + index);
          index = value.indexOf(selection.text,index + selection.text.length);
        }
      });
      if (!candidates.length) return;
      const near = doc.content.size * selection.fraction;
      const first = candidates.reduce((a,b) => Math.abs(a-near) <= Math.abs(b-near) ? a : b);
      view.dispatch(view.state.tr.setSelection(TextSelection.create(doc,first,first + selection.text.length)));
    },
    format(action) {
      const {state} = view;
      if (action === "undo" || action === "redo") return act(action === "undo" ? undo : redo);
      if (action === "clear") {
        const {from,to,empty} = state.selection;
        const tr = state.tr;
        if (empty) tr.setStoredMarks([]); else tr.removeMark(from,to);
        if (inside(state,[nodes.heading])) tr.setBlockType(from,to,nodes.paragraph);
        view.dispatch(tr);
        return view.focus();
      }
      if (!bb && inside(state,[nodes.quote]) && action !== "quote") return warn(messages.markdown_quote_plain);
      if (action === "link") return onLink();
      if (action === "heading") return act(setBlockType(inside(state,[nodes.heading]) ? nodes.paragraph : nodes.heading));
      if (action === "list" || action === "numbers") {
        const target = action === "list" ? nodes.bullets : nodes.numbers;
        if (inside(state,[target])) return act(liftListItem(nodes.item));
        if (inside(state,[nodes.item])) {
          const start = state.selection.$from;
          for (let d=start.depth; d>0; d--) {
            if ([nodes.numbers,nodes.bullets].includes(start.node(d).type)) {
              view.dispatch(state.tr.setNodeMarkup(start.before(d),target));
              return view.focus();
            }
          }
        }
        return act(wrapInList(target));
      }
      if (action === "quote") return act(inside(state,[nodes.quote]) ? lift : wrapIn(nodes.quote));
      if (action === "code" && inside(state,[nodes.codeblock])) return act(setBlockType(nodes.paragraph));
      if (action === "code" && (bb || !state.selection.$from.sameParent(state.selection.$to)))
        return act(setBlockType(nodes.codeblock));
      act(toggleMark(marks[action]));
    },
    placePhoto(token, action) { return placePhoto(view, token, action); },
    refreshPhoto(token) {
      const item = photoFor(token);
      if (!item) return;
      for (const block of view.dom.querySelectorAll("figure.editor-photo")) {
        if (block.dataset.photo !== token) continue;
        block.querySelector("figcaption").textContent = item.alt;
        const img = block.querySelector("img");
        if (img) img.alt = item.alt;
      }
    },
    standaloneLine(text) {
      const {tr,selection} = view.state;
      const paragraph = nodes.paragraph.create(null,schema.text(text));
      // Make the item a standalone paragraph, outside any surrounding marks.
      const empty = selection.$from.depth === 1 && !selection.$from.parent.content.size;
      const end = selection.$to.after(1);
      const start = empty ? selection.$from.before(1) : end;
      tr.replaceWith(start,end,[paragraph,nodes.paragraph.create()]);
      view.dispatch(tr.setSelection(TextSelection.create(tr.doc,start+paragraph.nodeSize+1)).scrollIntoView());
      view.focus();
    },
    linkText() {const {from,to} = view.state.selection; return view.state.doc.textBetween(from,to," ");},
    link(label,href) {
      const mark = marks.link.create({href});
      const tr = view.state.tr.replaceSelectionWith(schema.text(label,[mark]),false).scrollIntoView();
      view.dispatch(tr);
      view.focus();
      return view.state.doc === tr.doc;
    },
    smile(button) {
      if (inside(view.state,[nodes.codeblock]) || marks.code.isInSet(view.state.storedMarks || view.state.selection.$from.marks()))
        return warn(messages.smileys_in_code);
      const node = face(button);
      const {selection,tr} = view.state;
      const before = selection.$from.nodeBefore?.text || "";
      if (/\S$/.test(before)) tr.insertText(" ");
      tr.replaceSelectionWith(node,true).insertText(" ");
      view.dispatch(tr.scrollIntoView());
      view.focus();
    },
    quote(sources) {
      const {tr,doc} = view.state;
      const blocks = sources.flatMap(source => {
        const lines = source.trimEnd().split("\n").map(line => {
          const value = line.replace(/^> /,"");
          return nodes.paragraph.create(null,value ? schema.text(value) : null);
        });
        return [nodes.quote.create(null,lines), nodes.paragraph.create()];
      });
      const start = doc.childCount===1 && doc.firstChild.type === nodes.paragraph && !doc.firstChild.content.size ? 0 : doc.content.size;
      if (doc.lastChild.type === nodes.quote) blocks.unshift(nodes.paragraph.create());
      tr.replaceWith(start,doc.content.size,blocks);
      view.dispatch(tr.setSelection(TextSelection.atEnd(tr.doc)).scrollIntoView());
      view.focus();
      return view.state.doc === tr.doc;
    }
  };
};
