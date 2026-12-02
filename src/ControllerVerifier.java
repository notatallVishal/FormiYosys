/** @file : src/ControllerVerifier.java
 *  @brief : Check all paths of an exported strategy against a GR(1) contract.
 *  @author : vishal.
 *  File styled by GPT-6.
 *  @source https://github.com/SpectraSynthesizer/spectra-synt
 *  @see src/main.zig
 */
import java.io.*;
import java.util.*;
import net.sf.javabdd.BDD;
import tau.smlab.syntech.bddgenerator.BDDGenerator;
import tau.smlab.syntech.gameinput.model.GameInput;
import tau.smlab.syntech.gameinputtrans.TranslationProvider;
import tau.smlab.syntech.gameinputtrans.translator.DefaultTranslators;
import tau.smlab.syntech.gamemodel.GameModel;
import tau.smlab.syntech.jtlv.BDDPackage;
import tau.smlab.syntech.jtlv.Env;
import tau.smlab.syntech.jtlv.env.module.ModuleBDDField;
import tau.smlab.syntech.spectragameinput.SpectraInputProviderNoIDE;
import tau.smlab.syntech.games.controller.symbolic.SymbolicController;
import tau.smlab.syntech.games.controller.symbolic.SymbolicControllerChecker;

/** @type ControllerVerifier : Conservative static-strategy model checker. */
public class ControllerVerifier {
  /** @brief : Verify domain compatibility, input completeness, and all GR(1) obligations.
   *  @param spec Current Spectra contract path.
   *  @param prefix Previous controller export prefix.
   *  @return A verified, rejected, or unsupported verdict and its reason.
   *  @throws Exception When input loading or a verifier dependency fails.
   */
  static String verify(String spec, String prefix) throws Exception {
    BDDPackage.setCurrPackage(BDDPackage.JTLV);
    GameInput input = new SpectraInputProviderNoIDE().getGameInput(spec);
    if (!input.getWeightDefs().isEmpty()) return "unsupported: weighted specification";
    TranslationProvider.translate(input, DefaultTranslators.getDefaultTranslators());
    GameModel model = BDDGenerator.generateGameModel(input);
    if (model.getSys().hasExistReqs() || model.getEnv().hasExistReqs()) return "unsupported: existential requirements";
    if (!model.getSys().getAuxFields().isEmpty() || !model.getEnv().getAuxFields().isEmpty()) return "unsupported: generated auxiliary variables";
    // BDD exports use numeric variable IDs, so matching names alone is insufficient.
    List<String[]> rows;
    try (ObjectInputStream in = new ObjectInputStream(new FileInputStream(prefix + ".vars.doms"))) {
      in.setObjectInputFilter(info -> {
        Class<?> c = info.serialClass();
        if (info.depth() > 8 || info.references() > 100000 || info.arrayLength() > 100000) return ObjectInputFilter.Status.REJECTED;
        if (c == null || c == ArrayList.class || c == String[].class || c == Object[].class || c == String.class) return ObjectInputFilter.Status.ALLOWED;
        return ObjectInputFilter.Status.REJECTED;
      });
      Object object = in.readObject();
      if (!(object instanceof ArrayList<?>)) return "unsupported: variable metadata";
      rows = new ArrayList<>();
      for (Object row : (ArrayList<?>) object) {
        if (!(row instanceof String[])) return "unsupported: variable metadata";
        rows.add((String[]) row);
      }
    }
    Set<String> seen = new HashSet<>();
    int nextBit = 0;
    for (String[] row : rows) {
      if (row.length < 3 || !seen.add(row[1])) return "unsupported: variable metadata";
      String name = row[1];
      ModuleBDDField field = Env.getVar(name);
      if (name.equals("Zn") && field == null) field = model.getSys().addVar(name, 0, row.length - 3, false);
      if (field == null || !Arrays.equals(Arrays.copyOfRange(row, 2, row.length), Env.getValueNames(name).toArray(new String[0]))) return "unsupported: variable domains changed";
      boolean env = row[0].endsWith("_env");
      if ((!env && !row[0].endsWith("_sys")) || (env != model.getEnv().hasVar(name)) || (!env && !model.getSys().hasVar(name))) return "unsupported: variable ownership changed";
      int[] bits = field.getDomain().vars(), primes = field.getOtherDomain().vars();
      for (int i = 0; i < bits.length; i++) {
        if (bits[i] != nextBit++ || primes[i] != nextBit++) return "unsupported: variable ordering changed";
      }
    }
    for (ModuleBDDField f : model.getEnv().getAllFields()) if (!seen.contains(f.getName())) return "unsupported: variables changed";
    for (ModuleBDDField f : model.getSys().getAllFields()) if (!seen.contains(f.getName())) return "unsupported: variables changed";
    BDD init = Env.loadBDD(prefix + ".controller.init.bdd").exist(Env.globalPrimeVars());
    BDD trans = Env.loadBDD(prefix + ".controller.trans.bdd");
    SymbolicController controller = new SymbolicController(init, trans);
    if (!SymbolicControllerChecker.checkCompletenessForEnv(controller, model)) return "rejected: incomplete controller";
    if (!SymbolicControllerChecker.checkGR1Spec(controller, model)) return "rejected: specification violation";
    return "verified: all strategy paths satisfy the specification";
  }
  /** @brief : Print one machine-readable model-checking verdict.
   *  @param args Specification path and controller prefix.
   *  @return Completes on verification; exits with failure for other verdicts.
   */
  public static void main(String[] args) {
    String result;
    PrintStream output = System.out;
    System.setOut(new PrintStream(OutputStream.nullOutputStream()));
    try { result = args.length == 2 ? verify(args[0], args[1]) : "unsupported: expected specification and controller prefix"; }
    catch (Throwable e) { result = "unsupported: verifier error"; }
    System.setOut(output);
    String[] parts = result.split(": ", 2);
    System.out.println("{\"status\":\"" + parts[0] + "\",\"reason\":\"" + parts[1] + "\"}");
    if (!parts[0].equals("verified")) System.exit(1);
  }
}
