import tree_sitter
import tree_sitter_snail


def main() -> None:
    language = tree_sitter.Language(tree_sitter_snail.language())
    parser = tree_sitter.Parser(language)
    r = parser.parse(b"test")
    print("Hello from snail-scheme! 42")
