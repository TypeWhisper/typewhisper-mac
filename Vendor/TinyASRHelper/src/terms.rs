// SPDX-License-Identifier: GPL-3.0-or-later
//! Chooses the terms the recognition should prefer. The library takes only a few at once, and fewer do less harm,
//! so of a long list only those are handed over that resemble what was heard. A wrong choice changes nothing by
//! itself: the recognition still decides by the audio.

/// Most phrases the library looks at.
pub const LIMIT: usize = 64;
/// Longest run of heard words that is compared with a term.
const WINDOW: usize = 4;

pub struct Terms {
    all: Vec<String>,
    folded: Vec<Vec<char>>,
}

impl Terms {
    pub fn new(all: Vec<String>) -> Self {
        let folded = all.iter().map(|t| fold(t)).collect();
        Terms { all, folded }
    }

    /// Whether the choice depends on what was heard.
    pub fn is_long(&self) -> bool {
        self.all.len() > LIMIT
    }

    pub fn first(&self) -> Vec<&str> {
        self.all.iter().take(LIMIT).map(String::as_str).collect()
    }

    /// The terms that resemble the text most, in the order of the list.
    pub fn resembling(&self, text: &str) -> Vec<&str> {
        let words: Vec<Vec<char>> = text.split_whitespace().map(fold).collect();
        let mut windows: Vec<Vec<char>> = Vec::new();
        for start in 0..words.len() {
            let mut run = Vec::new();
            for word in words[start..].iter().take(WINDOW) {
                run.extend_from_slice(word);
                windows.push(run.clone());
            }
        }
        windows.sort_unstable();
        windows.dedup();
        let mut row = Vec::new();
        let mut ranked: Vec<(f32, usize)> = self
            .folded
            .iter()
            .enumerate()
            .map(|(index, term)| {
                let best = windows
                    .iter()
                    .map(|window| similarity(term, window, &mut row));
                (best.fold(0.0, f32::max), index)
            })
            .collect();
        ranked.sort_by(|a, b| b.0.total_cmp(&a.0).then(a.1.cmp(&b.1)));
        ranked.truncate(LIMIT);
        ranked.sort_unstable_by_key(|&(_, index)| index);
        ranked
            .into_iter()
            .map(|(_, index)| self.all[index].as_str())
            .collect()
    }
}

/// Letters and digits, with spellings of the same sound made alike.
fn fold(text: &str) -> Vec<char> {
    let mut result: Vec<char> = Vec::new();
    for c in text
        .chars()
        .flat_map(char::to_lowercase)
        .filter(|c| c.is_alphanumeric())
    {
        let c = match c {
            'ä' | 'é' | 'è' | 'ê' => 'e',
            'á' | 'à' | 'â' | 'å' | 'ã' => 'a',
            'ö' | 'ó' | 'ò' | 'ô' | 'ø' => 'o',
            'ü' | 'y' | 'í' | 'ì' | 'î' | 'j' => 'i',
            'ú' | 'ù' | 'û' => 'u',
            'c' | 'q' => 'k',
            'z' | 'ß' | 'ç' => 's',
            'w' => 'v',
            'h' if result.last() == Some(&'p') => {
                result.pop();
                'f'
            }
            c => c,
        };
        if result.last() != Some(&c) {
            result.push(c);
        }
    }
    result
}

/// 1 for the same letters, 0 for none in common.
fn similarity(a: &[char], b: &[char], row: &mut Vec<usize>) -> f32 {
    let longest = a.len().max(b.len());
    if longest == 0 || a.len().min(b.len()) * 2 < longest {
        return 0.0;
    }
    row.clear();
    row.extend(0..=b.len());
    for (i, x) in a.iter().enumerate() {
        let mut diagonal = row[0];
        row[0] = i + 1;
        for (j, y) in b.iter().enumerate() {
            let above = row[j + 1];
            row[j + 1] = (diagonal + usize::from(x != y)).min(above.min(row[j]) + 1);
            diagonal = above;
        }
    }
    1.0 - row[b.len()] as f32 / longest as f32
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn long_lists_are_reduced_to_what_was_heard() {
        let mut all: Vec<String> = (0..500).map(|i| format!("Filler{i}word")).collect();
        all.extend(["TypeWhisper", "Metoprolol", "Visual Studio Code"].map(String::from));
        let terms = Terms::new(all);
        assert!(terms.is_long());
        let chosen = terms.resembling("Ich nehme Metropolol mit Türwisper und visuell Studio Kot.");
        assert_eq!(chosen.len(), LIMIT);
        for term in ["TypeWhisper", "Metoprolol", "Visual Studio Code"] {
            assert!(chosen.contains(&term), "{term}");
        }
    }

    #[test]
    fn nothing_heard_and_odd_text_are_fine() {
        let terms = Terms::new(vec!["".into(), "中文".into(), "!".into()]);
        assert_eq!(terms.resembling("").len(), 3);
        assert_eq!(terms.resembling("中文 ... é").len(), 3);
        assert!(!terms.is_long());
    }
}
