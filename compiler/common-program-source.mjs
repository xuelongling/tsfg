// SPDX-License-Identifier: MIT
// Token guards consume the complete owned syntax, without a second checker or
// name resolver. Unrepresented source tokens cannot disappear from a program.
import {identifierName} from './module-facts.mjs';
import {sourceRange} from './typed-array-schema.mjs';
import {commonCheck as check,commonSame as same} from './common-program-common.mjs';

// The established constructor DTO retains the complete declaration as its
// nameRange because the original AST has no Name node. Keep that provenance;
// syntax consumers locate the actual keyword independently from source tokens.
export function commonCallableNameRange(grammar,fn,types) {
  if(!fn.ownerType||types.get(fn.ownerType)?.constructor?.id!==fn.id)return fn.nameRange;
  check(fn.name==='constructor'&&same(fn.nameRange,fn.declarationRange)&&fn.returnAnnotationRange===null,'source');
  const bounds=grammar.indices(fn.declarationRange);let cursor=bounds.first;
  while(cursor<bounds.end&&['public','private','protected'].includes(grammar.tokens[cursor].text))cursor++;
  const token=grammar.tokens[cursor];check(token?.text==='constructor','source');
  return {start:token.start,end:token.end};
}

export function commonSourceGrammar(source,spend) {
  const text=source.content,tokens=[];
  // Type-context closing angles are individual tokens (ReadSpan<i32>=...);
  // sequence() joins operator punctuation only where an owned operator says so.
  const pattern=/\/\*[\s\S]*?\*\/|\/\/[^\r\n\u2028\u2029]*|\s+|"(?:\\(?:\r\n|[\s\S])|[^"\\\r\n])*"|'(?:\\(?:\r\n|[\s\S])|[^'\\\r\n])*'|(?:\\u(?:\{[0-9a-fA-F]+\}|[0-9a-fA-F]{4})|[$_\p{ID_Start}])(?:\\u(?:\{[0-9a-fA-F]+\}|[0-9a-fA-F]{4})|[$\u200c\u200d\p{ID_Continue}])*|(?:0[xX][0-9a-fA-F_]+|0[bB][01_]+|0[oO][0-7_]+|[0-9][0-9_]*(?:\.[0-9_]*)?(?:[eE][+-]?[0-9_]+)?)|===|!==|&&=|\|\|=|\?\?=|=>|&&|\|\||\?\?|\+\+|--|[+*\/%&|^\-]=|[^\s]/guy;
  let position=0;
  while(position<text.length) {
    spend();pattern.lastIndex=position;const match=pattern.exec(text);check(match&&match.index===position,'source');
    position=pattern.lastIndex;if(/^\s|^\/\*|^\/\//u.test(match[0]))continue;
    check(tokens.length<50000,'limit');tokens.push({text:match[0],start:match.index,end:position});
  }
  function lower(position) {let left=0,right=tokens.length;while(left<right){spend();const middle=(left+right)>>>1;
    if(tokens[middle].start<position)left=middle+1;else right=middle;}return left;}
  function indices(range) {
    sourceRange(range,text);const first=lower(range.start),end=lower(range.end);
    check(first<end&&tokens[first].start===range.start&&tokens[end-1].end===range.end,'source');return {first,end};
  }
  function sequence(range,pieces,semicolon=false) {
    const bounds=indices(range);let cursor=bounds.first;
    for(const piece of pieces) {
      spend();if(typeof piece==='string'){let actual='';do{spend();actual+=tokens[cursor++]?.text??'';check(piece.startsWith(actual),'source');}while(actual!==piece);continue;}
      const selected=indices(piece);check(selected.first===cursor,'source');cursor=selected.end;
    }
    if(semicolon&&tokens[cursor]?.text===';')cursor++;
    check(cursor===bounds.end,'source');
  }
  const spelling=range=>{const {first,end}=indices(range);spend(end-first);return tokens.slice(first,end).map(t=>t.text);};
  const name=(range,expected)=>{indices(range);check(identifierName(text.slice(range.start,range.end))===expected,'source');};
  function body(range,rows) {
    const pieces=['{',...rows.map(row=>row.range),'}'];sequence(range,pieces);
  }
  function complete(segments,matchLocalExport=undefined) {
    let cursor=0;
    function localExports(limit) {
      while(cursor+1<limit&&tokens[cursor].text==='export'&&tokens[cursor+1].text==='{'){
        spend(2);cursor+=2;
        const identifier=()=>{
          check(cursor<limit,'export');spend();
          try{return identifierName(tokens[cursor++].text);}
          catch{check(false,'export','local export requires an original identifier');}
        };
        while(cursor<limit&&tokens[cursor].text!=='}'){
          const start=tokens[cursor].start,local=identifier();let exported=local;
          if(cursor<limit&&tokens[cursor].text==='as'){spend();cursor++;exported=identifier();}
          matchLocalExport(local,exported,{start,end:tokens[cursor-1].end});
          if(cursor>=limit||tokens[cursor].text!==',')break;
          spend();cursor++;
        }
        check(cursor<limit&&tokens[cursor].text==='}','export','original local export clause differs');spend();cursor++;
        if(cursor<limit&&tokens[cursor].text===';'){spend();cursor++;}
      }
    }
    for(const segment of [...segments].sort((a,b)=>a.start-b.start)) {
      spend();const selected=indices(segment);
      if(matchLocalExport)localExports(selected.first);
      check(selected.first===cursor,'source','unrepresented or overlapping top-level declaration');cursor=selected.end;
      while(tokens[cursor]?.text===';')cursor++;
    }
    if(matchLocalExport)localExports(tokens.length);
    check(cursor===tokens.length,'source','complete source declaration coverage differs');
  }
  return {source,text,tokens,indices,sequence,spelling,name,body,complete,
    slice:range=>text.slice(range.start,range.end)};
}

let activeScalarAliasEdits=null;

export function withScalarAliasRecorder(fn) {
  const prev=activeScalarAliasEdits;
  const edits=[];
  activeScalarAliasEdits=edits;
  try {
    const value=fn();
    return {value,edits};
  } finally {
    activeScalarAliasEdits=prev;
  }
}

export function commonTypeSyntax(grammar,range,typeId,types,spend,aliases=[],visible=null,implicitUndefined=false) {
  const tokens=grammar.spelling(range),bounds=grammar.indices(range),origins=[];let cursor=0;
  const take=text=>check(tokens[cursor++]===text,'source','concrete type annotation differs');
  function parse(depth=0) {
    spend();check(depth<=32,'limit');let result;const first=cursor;
    if(tokens[cursor]==='('){
      cursor++;const saved=cursor;let functionType=tokens[cursor]===')'||tokens[cursor+1]===':';
      if(functionType){const parameters=[];while(tokens[cursor]!==')'){spend();identifierName(tokens[cursor++]);take(':');parameters.push(union(depth+1));if(tokens[cursor]!==',')break;cursor++;}take(')');take('=>');result={kind:'function',parameters,returnType:union(depth+1),
        range:{start:grammar.tokens[bounds.first+first].start,end:grammar.tokens[bounds.first+cursor-1].end}};}
      else {cursor=saved;result=union(depth+1);take(')');}
    }
    else {
      const tokenIdx=bounds.first+cursor;
      const spelling=tokens[cursor++];check(typeof spelling==='string','source');const name=identifierName(spelling);
      if(['Array','ReadSpan'].includes(name)&&tokens[cursor]==='<') {
        cursor++;const element=union(depth+1);take('>');result={kind:name==='Array'?'array':'readSpan',element};
      }else result={name,tokenRange:{start:grammar.tokens[tokenIdx].start,end:grammar.tokens[tokenIdx].end}};
    }
    while(tokens[cursor]==='['){cursor++;take(']');result={kind:'array',element:result};}return result;
  }
  function union(depth) {const members=[parse(depth)];while(tokens[cursor]==='|'){cursor++;members.push(parse(depth));}
    return members.length===1?members[0]:{kind:'union',members};}
  function matches(node,id) {
    const before=origins.length,result=matchesShape(node,id);if(!result)origins.length=before;return result;
  }
  function matchesShape(node,id) {
    spend();const type=types.get(id);check(type,'type');
    if(node.name){if(visible?.get(node.name)===id&&['reference','value'].includes(type.kind))return true;
      for(const alias of aliases){spend();if(alias.sourcePath===grammar.source.path&&alias.name===node.name&&alias.type===id)return true;}}
    if(type.kind==='function'){
      const matched=node.kind==='function'&&node.parameters.length===type.parameters.length&&node.parameters.every((p,i)=>matches(p,type.parameters[i]))&&matches(node.returnType,type.returnType);
      if(matched){spend();origins.push({range:node.range,type:id});}return matched;
    }
    if(type.kind==='union'){
      if(node.kind!=='union')return false;const members=new Set();
      return node.members.every(child=>{spend();const member=type.members.find(id=>matches(child,id));
        if(member!==undefined)members.add(member);return member!==undefined;})&&members.size===type.members.length;
    }
    if(['array','readSpan'].includes(type.kind))return node.kind===type.kind&&matches(node.element,type.elementType);
    const name=type.name??(['reference','value'].includes(type.kind)?type.nominalKey.declarationPath.at(-1):type.kind);
    if(node.name===name)return true;
    if((node.name==='number'&&name==='f64')||(node.name==='boolean'&&name==='bool')){
      if(activeScalarAliasEdits&&node.tokenRange){
        activeScalarAliasEdits.push({sourcePath:grammar.source.path,start:node.tokenRange.start,end:node.tokenRange.end,replacement:name});
      }
      return true;
    }
    return false;
  }
  const annotation=union(0);
  let annotationMatches=matches(annotation,typeId);
  if(!annotationMatches&&implicitUndefined){
    const memberCount=annotation.kind==='union'?annotation.members.length:1;
    spend(memberCount+3); // Copied slots, undefined node and union wrapper, before allocation.
    const members=annotation.kind==='union'?[...annotation.members,{name:'undefined'}]:[annotation,{name:'undefined'}];
    annotationMatches=matches({kind:'union',members},typeId);
  }
  check(annotationMatches&&cursor===tokens.length,'source','annotation does not name its concrete type');
  return origins;
}

export function commonSourceAccess(grammar,range,nameRange,access) {
  const prefix=grammar.tokens.slice(grammar.indices(range).first,grammar.indices(nameRange).first).map(t=>t.text);
  const modifiers=prefix.filter(token=>['public','private','protected'].includes(token));
  check(modifiers.length<=1&&(modifiers[0]??'public')===access,'permission');
}
